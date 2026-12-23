# Shared by run.sh and the offline supervisor tests. Keep interface and
# gateway in the same route snapshot, especially when a VPN is connecting.
read_route() {
    route_info=$(/sbin/route -n get default 2>/dev/null) || route_info=
    route_iface=
    route_gateway=
    while read -r key value rest; do
        case "$key" in
            interface:) route_iface=$value ;;
            gateway:) route_gateway=$value ;;
        esac
    done <<EOF
$route_info
EOF
    wait_reason=network
    case "$route_iface" in
        utun*|tun*|ppp*|ipsec*) wait_reason=vpn; return 1 ;;
        en[0-9]*) ;;
        *) return 1 ;;
    esac
    case "$route_gateway" in ''|*[!0-9.]*) return 1 ;; esac
    return 0
}

read_link() {
    link_info=$(/sbin/ifconfig "$1" 2>/dev/null) || return 1
    link_mac=
    link_mtu=
    link_ip=
    while read -r key value rest; do
        case "$key" in
            "$1:") link_mtu=${rest#*mtu }; link_mtu=${link_mtu%% *} ;;
            ether) link_mac=$value ;;
            inet) if [ -z "$link_ip" ]; then link_ip=$value; fi ;;
            status:) [ "$value" != inactive ] || return 1 ;;
        esac
    done <<EOF
$link_info
EOF
    case "$link_mac" in *:*:*:*:*:*) ;; *) return 1 ;; esac
    case "$link_mtu" in ''|*[!0-9]*) return 1 ;; esac
    [ "$link_mtu" -ge 68 ] && [ -n "$link_ip" ]
}

gateway_mac() {
    /usr/sbin/arp -n -i "$1" "$2" 2>/dev/null |
        /usr/bin/awk -v dev="$1" '$4 ~ /:.*:.*:.*:.*:/ && $6 == dev {print $4; exit}'
}

network_available() {
    read_route && read_link "$route_iface" || return 1
    # Never configure a unit that belongs to another application.
    if /sbin/ifconfig utun50 >/dev/null 2>&1; then wait_reason=vpn; return 1; fi
    PHYSICAL_IFACE=$route_iface
    PHYSICAL_MTU=$link_mtu
    SOURCE_MAC=$link_mac
    SOURCE_IP=$link_ip
    GATEWAY=$route_gateway
    GATEWAY_MAC=$(gateway_mac "$PHYSICAL_IFACE" "$GATEWAY")
    if [ -z "$GATEWAY_MAC" ]; then
        /sbin/ping -c 1 -t 1 "$GATEWAY" >/dev/null 2>&1 || true
        GATEWAY_MAC=$(gateway_mac "$PHYSICAL_IFACE" "$GATEWAY")
    fi
    [ -n "$GATEWAY_MAC" ]
}

wait_for_network() {
    last_reason=
    while ! network_available; do
        if [ "$last_reason" != "$wait_reason" ]; then
            printf '%s %s\n' "$$" "$wait_reason" > "$WAIT_FILE"
            log_warning "Interception paused ($wait_reason)"
            last_reason=$wait_reason
        fi
        if [ -z "$WATCHDOG_PID" ]; then start_watch 0; fi
        IFS= read -r event <&5 || return 1
    done
    stop_watch
    /bin/rm -f "$WAIT_FILE"
    if [ -n "$last_reason" ]; then log_warning 'Physical network available'; fi
}

# Open one private event pipe per generation. Unlink it once connected.
start_watch() {
    /bin/rm -f "$EVENT_FILE"
    /usr/bin/mkfifo -m 600 "$EVENT_FILE"
    "$BASE/bin/network-watch" "$$" "$1" "$UPLOAD_FILE" "$VOICE_FILE" "$VOICE_FILE.peers" "${PHYSICAL_IFACE:-}" >"$EVENT_FILE" &
    WATCHDOG_PID=$!
    exec 5<"$EVENT_FILE"
    /bin/rm -f "$EVENT_FILE"
}

stop_watch() {
    if [ -n "$WATCHDOG_PID" ]; then
        kill "$WATCHDOG_PID" 2>/dev/null || true
        wait "$WATCHDOG_PID" 2>/dev/null || true
        WATCHDOG_PID=
        exec 5<&-
    fi
}

same_network() {
    read_route && [ "$route_iface" = "$PHYSICAL_IFACE" ] &&
        [ "$route_gateway" = "$GATEWAY" ] && read_link "$PHYSICAL_IFACE" &&
        [ "$link_mtu" = "$PHYSICAL_MTU" ] && [ "$link_ip" = "$SOURCE_IP" ] &&
        [ "$link_mac" = "$SOURCE_MAC" ] || return 1
    [ "$(gateway6_on_interface)" = "$GATEWAY6" ] || return 1
    current_mac=$(gateway_mac "$PHYSICAL_IFACE" "$GATEWAY")
    # Idle neighbour entries expire normally. After wake or a network event
    # resolve the router again before continuing with a cached MAC.
    if [ -z "$current_mac" ] && [ "$1" != check ]; then
        /sbin/ping -c 1 -t 1 "$GATEWAY" >/dev/null 2>&1 || true
        current_mac=$(gateway_mac "$PHYSICAL_IFACE" "$GATEWAY")
        [ -n "$current_mac" ] || return 1
    fi
    [ -z "$current_mac" ] || [ "$current_mac" = "$GATEWAY_MAC" ] || return 1
    current_mac6=$(gateway6_mac)
    if [ -n "$GATEWAY6_MAC" ] && [ -z "$current_mac6" ] && [ "$1" != check ]; then
        /sbin/ping6 -c 1 -W 1000 "$GATEWAY6" >/dev/null 2>&1 || true
        current_mac6=$(gateway6_mac)
        [ -n "$current_mac6" ] || return 1
    fi
    [ -z "$current_mac6" ] || [ "$current_mac6" = "$GATEWAY6_MAC" ]
}
