#!/bin/sh
set -eu

DATA_ROOT=$1
BASE='/Library/Application Support/ZapretMac'
ANCHOR=com.apple/zapret-macos
TOKEN_FILE=/var/run/zapret-macos.pf-token
KEEPINIT_FILE=/var/db/zapret-macos.keepinit
PID_FILE=/var/run/zapret-macos.engine.pid
READY_FILE=/var/run/zapret-macos.ready
UPLOAD_FILE=/var/run/zapret-macos.uploads
UPLOAD_RULES=
ENGINE_PID=
WATCHDOG_PID=

case "$DATA_ROOT" in
    /Users/*/'Library/Application Support/ZapretMac') ;;
    *) exit 1 ;;
esac

log_warning() {
    printf '%s run.sh[%s]: %s\n' "$(/bin/date '+%Y-%m-%dT%H:%M:%S%z')" "$$" "$*" >>"$BASE/engine.log" 2>/dev/null || true
}

if [ -s "$KEEPINIT_FILE" ]; then
    /usr/sbin/sysctl -w net.inet.tcp.keepinit=7000 >/dev/null
fi

clear_intercept() {
    /sbin/pfctl -a "$ANCHOR" -F all >/dev/null 2>&1 || true
    /sbin/pfctl -a "$ANCHOR/uploads" -F rules >/dev/null 2>&1 || true
    UPLOAD_RULES=
}

refresh_uploads() {
    [ -s "$UPLOAD_FILE" ] || return 0
    now=$(/bin/date +%s)
    if [ -z "$UPLOAD_RULES" ]; then
        # Avoid enumerating every TCP socket when there are no recent hints.
        modified=$(/usr/bin/stat -f %m "$UPLOAD_FILE") || return 0
        [ "$((now - modified))" -le 8 ] || return 0
    fi
    # Keep the regular PF rules in place during updates. A socket disappears
    # from the child anchor once it leaves ESTABLISHED. No persistent states.
    # A failed netstat is not evidence that every socket closed. Keep PF
    # unchanged on a failed or partial pipeline, and retry on the next tick.
    next_rules=$(set -o pipefail; {
        printf '%s\n' "$UPLOAD_RULES"
        /usr/sbin/netstat -anlv -p tcp
    } | /usr/bin/awk -v now="$now" -f "$BASE/upload-rules.awk" "$UPLOAD_FILE" -) || return 0
    [ "$next_rules" != "$UPLOAD_RULES" ] || return 0
    # Read old counters before PF replaces the child rules. Log aggregate
    # traffic only, so actual matches can be distinguished from rule creation.
    if [ -n "$UPLOAD_RULES" ]; then
        totals=$(/sbin/pfctl -a "$ANCHOR/uploads" -v -s rules 2>/dev/null |
            /usr/bin/awk '/Packets:.*Bytes:/ {
                for (i=1; i<NF; i++) {
                    if ($i=="Packets:") packets+=$(i+1)
                    if ($i=="Bytes:") bytes+=$(i+1)
                }
                found=1
            } END { if (found) printf "%.0f packets, %.0f bytes", packets, bytes }')
        if [ -n "$totals" ]; then log_warning "Direct HTTPS traffic: $totals"; fi
    fi
    if printf '%s\n' "$next_rules" | /sbin/pfctl -q -a "$ANCHOR/uploads" -f -; then
        UPLOAD_RULES=$next_rules
        count=$(printf '%s\n' "$UPLOAD_RULES" | /usr/bin/awk 'NF { n++ } END { print n+0 }')
        log_warning "Direct HTTPS uploads: $count"
    else
        log_warning 'Cannot update HTTPS upload rules'
    fi
}

release_pf_token() {
    if [ -s "$TOKEN_FILE" ]; then
        TOKEN=$(/bin/cat "$TOKEN_FILE" 2>/dev/null || true)
        if [ -n "$TOKEN" ]; then /sbin/pfctl -X "$TOKEN" >/dev/null 2>&1 || true; fi
        /bin/rm -f "$TOKEN_FILE"
    fi
}

cleanup() {
    trap - EXIT
    trap '' INT TERM HUP
    # Prevent a delayed watchdog signal from interrupting cleanup.
    if [ -n "$WATCHDOG_PID" ]; then
        kill "$WATCHDOG_PID" >/dev/null 2>&1 || true
        wait "$WATCHDOG_PID" >/dev/null 2>&1 || true
    fi
    /bin/rm -f "$READY_FILE"
    clear_intercept
    if [ -n "$ENGINE_PID" ]; then
        kill "$ENGINE_PID" >/dev/null 2>&1 || true
        I=0
        while kill -0 "$ENGINE_PID" 2>/dev/null && [ "$I" -lt 20 ]; do
            sleep 0.1
            I=$((I + 1))
        done
        if kill -0 "$ENGINE_PID" 2>/dev/null; then
            kill -9 "$ENGINE_PID" >/dev/null 2>&1 || true
        fi
        wait "$ENGINE_PID" >/dev/null 2>&1 || true
    fi
    /bin/rm -f "$PID_FILE" "$UPLOAD_FILE"
    release_pf_token
}

trap cleanup EXIT
trap 'exit 1' INT TERM HUP
/bin/rm -f "$READY_FILE" "$PID_FILE"
clear_intercept
release_pf_token
# Reclaim only a stale process belonging to this installation. Other
# deployments of zapret2 must never be stopped by this supervisor.
for pid in $(/bin/sh "$BASE/status.sh" --engine-pids); do
    kill -9 "$pid" 2>/dev/null || true
done
# A different VPN may own this unit. Never configure a pre-existing tunnel.
I=0
while /sbin/ifconfig utun50 >/dev/null 2>&1; do
    I=$((I + 1))
    if [ "$I" -gt 30 ]; then
        log_warning 'utun50 is occupied by another process'
        exit 1
    fi
    sleep 0.1
done

PHYSICAL_IFACE=$(/sbin/route -n get default | /usr/bin/awk '/interface:/{print $2; exit}')
GATEWAY=$(/sbin/route -n get default | /usr/bin/awk '/gateway:/{print $2; exit}')
if [ -z "$PHYSICAL_IFACE" ] || [ -z "$GATEWAY" ]; then
    log_warning 'No usable IPv4 default route'
    exit 1
fi
/sbin/ping -c 1 -t 1 "$GATEWAY" >/dev/null 2>&1 || true
GATEWAY_MAC=$(/usr/sbin/arp -n "$GATEWAY" | /usr/bin/awk '/ at /{print $4; exit}')
case "$GATEWAY_MAC" in
    *:*:*:*:*:*) ;;
    *) log_warning "Unable to resolve gateway $GATEWAY on $PHYSICAL_IFACE"; exit 1 ;;
esac
SOURCE_MAC=$(/sbin/ifconfig "$PHYSICAL_IFACE" 2>/dev/null | /usr/bin/awk '/ether /{print $2; exit}')
PHYSICAL_MTU=$(/sbin/ifconfig "$PHYSICAL_IFACE" 2>/dev/null | /usr/bin/awk '{for (i=1;i<NF;i++) if ($i=="mtu") {print $(i+1); exit}}')
case "$PHYSICAL_MTU" in ''|*[!0-9]*) exit 1 ;; esac
[ "$PHYSICAL_MTU" -ge 68 ] || exit 1
case "$SOURCE_MAC" in
    *:*:*:*:*:*) ;;
    *) exit 1 ;;
esac

gateway6_on_interface() {
    /sbin/route -n get -inet6 default 2>/dev/null | /usr/bin/awk -v iface="$PHYSICAL_IFACE" '
        /gateway:/ {gateway = $2}
        /interface:/ {dev = $2}
        END {if (dev == iface) print gateway}'
}
gateway6_mac() {
    [ -n "$GATEWAY6" ] || return 0
    /usr/sbin/ndp -n "$GATEWAY6" 2>/dev/null | /usr/bin/awk -v iface="$PHYSICAL_IFACE" '
        $3 == iface && $2 ~ /^([[:xdigit:]]{1,2}:){5}[[:xdigit:]]{1,2}$/ {print $2; exit}'
}
GATEWAY6=$(gateway6_on_interface)
GATEWAY6_MAC=
if [ -n "$GATEWAY6" ]; then
    GATEWAY6_MAC=$(gateway6_mac)
    if [ -z "$GATEWAY6_MAC" ]; then
        /sbin/ping6 -c 1 -W 1000 "$GATEWAY6" >/dev/null 2>&1 || true
        GATEWAY6_MAC=$(gateway6_mac)
    fi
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
    # Write the copy next to its final name and rename it into place, so an
    # interrupted start never leaves a half-copied list for the next run.
    /usr/bin/install -m 0644 "$SOURCE_LIST" "$RUNTIME_LISTS/.$NAME.new"
    /bin/mv -f "$RUNTIME_LISTS/.$NAME.new" "$RUNTIME_LISTS/$NAME"
done
/usr/sbin/chown -R root:wheel "$RUNTIME_LISTS"
/bin/chmod 755 "$RUNTIME_LISTS"

IPSET_MODE=$(/usr/bin/tr -d '[:space:]' <"$DATA_ROOT/ipset-mode" 2>/dev/null || true)
case "$IPSET_MODE" in
    loaded) IPSET="$RUNTIME_LISTS/ipset-all.txt" ;;
    any) IPSET="$BASE/ipset-any.txt" ;;
    *) IPSET="$BASE/ipset-none.txt" ;;
esac

WS_MODE=$(/usr/bin/tr -d '[:space:]' <"$DATA_ROOT/youtube-ws" 2>/dev/null || true)
case "$WS_MODE" in disabled|ws-fake|ws-disorder|ws-disorder2) ;; *) WS_MODE=ws-disorder ;; esac
if [ "$WS_MODE" != disabled ]; then export ZAPRET_OBSERVE_TLS=1; fi
GAME_MODE=$(/usr/bin/tr -d '[:space:]' <"$DATA_ROOT/game-filter" 2>/dev/null || true)
GAME_TCP=12
GAME_UDP=12
if [ "$GAME_MODE" = tcp ] || [ "$GAME_MODE" = all ]; then
    if ! GAME_TCP=$(/bin/sh "$BASE/game-ports.sh" "$DATA_ROOT/game-ports-tcp"); then
        GAME_TCP=12
        log_warning 'game-ports-tcp is invalid; disabling TCP Game Filter'
    fi
fi
if [ "$GAME_MODE" = udp ] || [ "$GAME_MODE" = all ]; then
    if ! GAME_UDP=$(/bin/sh "$BASE/game-ports.sh" "$DATA_ROOT/game-ports-udp"); then
        GAME_UDP=12
        log_warning 'game-ports-udp is invalid; disabling UDP Game Filter'
    fi
fi
/bin/sh "$BASE/render-profile.sh" "$BASE" "$RUNTIME_LISTS" "$IPSET" "$STRATEGY" "$WS_MODE" "$GAME_TCP" "$GAME_UDP" > /var/run/zapret-macos.conf
printf '%s\n' "--pidfile=$PID_FILE" >> /var/run/zapret-macos.conf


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
# An inherited write-only file keeps the engine unprivileged. Its bounded
# records contain only addresses and ports, and disappear with this service.
/bin/rm -f "$UPLOAD_FILE"
(umask 077; : >"$UPLOAD_FILE")
ZAPRET_UPLOAD_FD=3 "$BASE/bin/utunws" @/var/run/zapret-macos.conf 3>"$UPLOAD_FILE" >>"$BASE/engine.log" 2>&1 &
ENGINE_PID=$!

I=0
while [ "$(/bin/cat "$PID_FILE" 2>/dev/null || true)" != "$ENGINE_PID" ] || ! /sbin/ifconfig utun50 >/dev/null 2>&1; do
    I=$((I + 1))
    if ! kill -0 "$ENGINE_PID" 2>/dev/null || [ "$I" -gt 100 ]; then exit 1; fi
    sleep 0.1
done
kill -0 "$ENGINE_PID" 2>/dev/null || exit 1
/sbin/ifconfig utun50 10.77.0.1 10.77.0.2 netmask 255.255.255.255 mtu "$PHYSICAL_MTU" up
"$BASE/watchdog.sh" $$ "$ENGINE_PID" &
WATCHDOG_PID=$!

# Hold our own PF reference even when another service enabled PF first.
PF_ENABLE=$(/sbin/pfctl -E 2>&1) || { log_warning "$PF_ENABLE"; exit 1; }
TOKEN=$(printf '%s\n' "$PF_ENABLE" | /usr/bin/awk '/Token :/ { print $3; exit }')
case "$TOKEN" in
    ''|*[!0-9]*) log_warning 'Failed to obtain PF enable token'; exit 1 ;;
esac
printf '%s\n' "$TOKEN" > "$TOKEN_FILE"

PF_TCP="80,443,2048,2053,2083,2087,2096,8443,$(printf '%s' "$GAME_TCP" | tr '-' ':')"
PF_UDP="443,19294:19344,50000:50100,$(printf '%s' "$GAME_UDP" | tr '-' ':')"
# Traffic to private, link-local, multicast and broadcast addresses must not
# enter the tunnel. The engine can only reinject through the gateway MAC, so
# routing LAN hosts through it would break local services (router UI, NAS,
# printers). These rules precede route-to, which makes them win.
write_local_bypass() {
    printf '%s\n' \
      "pass out quick on $PHYSICAL_IFACE inet from any to { 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 255.255.255.255/32 } no state" \
      "pass out quick on $PHYSICAL_IFACE inet6 from any to { ::1/128, fe80::/10, fc00::/7, ff00::/8 } no state"
}
# Intercept traffic owned by real login accounts only. "> root" also matched
# system daemons on UIDs 1-499, such as mDNSResponder and networkd, which are
# never the target of a bypass strategy. Reinjection does not rely on this
# clause: the engine writes frames through BPF and its own raw sends, neither
# of which is evaluated against this anchor.
write_rules() {
    family=$1
    peer=$2
    printf '%s\n' \
      "pass out quick on $PHYSICAL_IFACE route-to (utun50 $peer) $family proto tcp from any to any port {$PF_TCP} user { >= 500 } no state" \
      "pass out quick on $PHYSICAL_IFACE route-to (utun50 $peer) $family proto udp from any to any port {$PF_UDP} user { >= 500 } no state"
    # Discord can dynamically assign ports beyond the historical ranges. Only
    # expand interception to addresses in the bundled list of voice networks.
    if [ "$family" = inet ]; then
        printf '%s\n' "pass out quick on $PHYSICAL_IFACE route-to (utun50 $peer) inet proto udp from any to <zapret_discord_voice> port 1024:65535 user { >= 500 } no state"
    fi
}
if [ -n "$GATEWAY6_MAC" ] && [ "$PHYSICAL_MTU" -ge 1280 ]; then
    /sbin/ifconfig utun50 inet6 fd77:7a70:7265::1 fd77:7a70:7265::2 prefixlen 128 alias
fi
install_intercept() {
    {
        printf 'table <zapret_discord_voice> const file "%s"\n' "$BASE/discord-voice-ips.txt"
        write_local_bypass
        printf 'anchor "uploads" out quick on %s proto tcp from any to any port 443 user { >= 500 }\n' "$PHYSICAL_IFACE"
        write_rules inet 10.77.0.2
        if [ -n "$GATEWAY6_MAC" ] && [ "$PHYSICAL_MTU" -ge 1280 ]; then write_rules inet6 fd77:7a70:7265::2; fi
    } | /sbin/pfctl -a "$ANCHOR" -f -
    /bin/sh "$BASE/status.sh" --pf-only || { log_warning 'PF interception anchor is not attached'; exit 1; }
    kill -0 "$ENGINE_PID" 2>/dev/null || exit 1
    printf '%s\n' "$ENGINE_PID" > "$READY_FILE"
}
install_intercept
log_warning "Engine $ENGINE_PID ready on $PHYSICAL_IFACE gateway $GATEWAY MTU $PHYSICAL_MTU"

# The gateway MAC and interface are captured once and baked into the pf
# rules and the engine environment, so they cannot be updated in place.
# Both exits below are deliberate failures: the plist sets KeepAlive with
# SuccessfulExit=false, so a non-zero status is what makes launchd rebuild
# the whole setup. Leaving either path as a success would silently keep
# routing through a stale gateway after the network changed.
# A clean stop goes through stop.sh, which disables the job first, so
# these restarts never fight an intentional shutdown.
SUSPENDED=0
while kill -0 "$ENGINE_PID" 2>/dev/null; do
    sleep 1
    if [ "$SUSPENDED" -eq 0 ]; then refresh_uploads; fi
    sleep 1
    CURRENT_IFACE=$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/interface:/{print $2; exit}')
    CURRENT_GATEWAY=$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/gateway:/{print $2; exit}')
    CURRENT_MAC=$(/usr/sbin/arp -n "$GATEWAY" 2>/dev/null | /usr/bin/awk '/ at /{print $4; exit}')
    case "$CURRENT_MAC" in
        *:*:*:*:*:*) ;;
        *) CURRENT_MAC= ;;
    esac
    CURRENT_SOURCE_MAC=$(/sbin/ifconfig "$PHYSICAL_IFACE" 2>/dev/null | /usr/bin/awk '/ether /{print $2; exit}')
    CURRENT_MTU=$(/sbin/ifconfig "$PHYSICAL_IFACE" 2>/dev/null | /usr/bin/awk '{for (i=1;i<NF;i++) if ($i=="mtu") {print $(i+1); exit}}')
    CURRENT_GATEWAY6_MAC=$(gateway6_mac)
    # An empty ARP/NDP entry is not a change: entries expire when idle. Only a
    # resolved but different MAC means the next hop moved and the MACs baked
    # into the engine and the raw sender are stale.
    if [ "$CURRENT_IFACE" != "$PHYSICAL_IFACE" ] || \
       [ "$CURRENT_GATEWAY" != "$GATEWAY" ] || \
       [ "$CURRENT_MTU" != "$PHYSICAL_MTU" ] || \
       [ "$(gateway6_on_interface)" != "$GATEWAY6" ] || \
       { [ -n "$CURRENT_MAC" ] && [ "$CURRENT_MAC" != "$GATEWAY_MAC" ]; } || \
       { [ -n "$CURRENT_SOURCE_MAC" ] && [ "$CURRENT_SOURCE_MAC" != "$SOURCE_MAC" ]; } || \
       { [ -n "$CURRENT_GATEWAY6_MAC" ] && [ "$CURRENT_GATEWAY6_MAC" != "$GATEWAY6_MAC" ]; }; then
        if [ "$SUSPENDED" -eq 1 ]; then
            log_warning "Network change confirmed; restart engine (interface=$CURRENT_IFACE gateway=$CURRENT_GATEWAY MTU=$CURRENT_MTU)"
            exit 1
        fi
        log_warning 'Network change detected; temporarily suspend interception'
        /bin/rm -f "$READY_FILE"
        clear_intercept
        SUSPENDED=1
    elif [ "$SUSPENDED" -eq 1 ]; then
        log_warning 'Original network restored; resume interception without restarting'
        install_intercept
        SUSPENDED=0
    elif ! /bin/sh "$BASE/status.sh" --pf-only; then
        log_warning 'PF disabled or interception rules removed; restart engine'
        exit 1
    else
        refresh_uploads
    fi
done
log_warning "Engine $ENGINE_PID exited; restart service"
exit 1
