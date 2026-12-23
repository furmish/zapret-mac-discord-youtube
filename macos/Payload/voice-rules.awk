# The first file is the engine's fixed-size ring. Never copy a line of it
# into PF. The second input contains our previous snapshot and netstat.
function host(endpoint,    h) { h = endpoint; sub(/\.[0-9]+$/, "", h); return h }
function port(endpoint,    p) {
    p = endpoint; sub(/^.*\./, "", p)
    return (p ~ /^[1-9][0-9]*$/ && p+0 <= 65535) ? p : 0
}
function family(address,    oct,i) {
    if (address ~ /^([0-9]+\.){3}[0-9]+$/) {
        split(address, oct, ".")
        for (i=1; i<=4; i++) if (oct[i]+0 > 255) return ""
        return "inet"
    }
    if (address ~ /^[0-9a-fA-F:]+$/ && index(address, ":")) return "inet6"
    return ""
}
FILENAME == ARGV[1] {
    if (NF != 4 || $1 !~ /^[0-9]+$/ || $1 > now || now-$1 > 8 ||
        $4 !~ /^[1-9][0-9]{0,14}$/ || !port($2) || !port($3)) next
    af = family(host($2))
    if (!af || af != family(host($3))) next
    # Slot order is not time order after wrap. One destination per local endpoint.
    if (!($2 in newest)) order[++count] = $2
    if ($4+0 > newest[$2]) {
        newest[$2] = $4+0
        target[$2] = $3
    }
    if ($4+0 > highest) highest = $4+0
    next
}
$1 == "cursor" { cursor = $2+0; next }
$1 == "flow" {
    if (!($2 in newest)) order[++count] = $2
    previous[$2] = $3
    next
}
$1 ~ /^udp(4|6|46)$/ { sockets[port($4)] = 1 }
END {
    # Consume even rejected hints. Reusing the port cannot revive a closed flow.
    printf "cursor %.0f\n", (highest > cursor ? highest : cursor)
    for (i=1; i<=count && total<64; i++) {
        local = order[i]
        peer = newest[local] > cursor ? target[local] : previous[local]
        if (!peer || !(port(local) in sockets)) continue
        print "flow", local, peer
        rules[++total] = "pass out quick " family(host(local)) " proto udp from " host(local) " port " port(local) " to " host(peer) " port " port(peer) " no state"
    }
    print "--"
    for (i=1; i<=total; i++) print rules[i]
}
