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
        sleep 3
    done
    /bin/rm -f "$WAIT_FILE"
    if [ -n "$last_reason" ]; then log_warning 'Physical network available'; fi
}
