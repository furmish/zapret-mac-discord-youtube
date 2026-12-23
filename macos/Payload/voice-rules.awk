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
    owner[$2] = $4
    active[$2] = $5
    started[$2] = $6
    next
}
$1 == "sample" { rx[$2,$3,$4] = $5; tx[$2,$3,$4] = $6; next }
$1 == "voice-unavailable" { unavailable = 1; next }
$1 == "discord" && $2 ~ /^[1-9][0-9]*$/ { discord[$2] = 1; next }
# macOS netstat -anlv: process:pid can contain spaces. gencnt distinguishes
# sockets even when the process reuses the same address and port between ticks.
$1 ~ /^udp(4|6|46)$/ && port($4) {
    id = ""
    for (j=10; j+3<=NF; j++) {
        if ($j !~ /:[1-9][0-9]*$/) continue
        pid = $j; sub(/^.*:/, "", pid)
        generation = $(j+3)
        if ((pid in discord) && generation ~ /^[[:xdigit:]]{16}$/ && generation !~ /^0+$/)
            id = pid ":" generation
        break
    }
    p = port($4); number[p]++
    k = p SUBSEP number[p]
    proto[k] = $1; bindaddr[k] = $4; remote[k] = $5; identity[k] = id
}
function socket_id(local, peer,    p,af,n,k,found,result) {
    p = port(local); af = family(host(local)) == "inet" ? "udp4" : "udp6"
    for (n=1; n<=number[p]; n++) {
        k = p SUBSEP n
        if (proto[k] != af && proto[k] != "udp46") continue
        if (bindaddr[k] != "*." p && bindaddr[k] != local) continue
        if (remote[k] != "*.*" && remote[k] != peer) continue
        if (++found > 1) return ""
        result = identity[k]
    }
    return result
}
END {
    # Consume even rejected hints. Reusing the port cannot revive a closed flow.
    printf "cursor %.0f\n", (highest > cursor ? highest : cursor)
    for (i=1; i<=count && candidates<64; i++) {
        local = order[i]
        peer = newest[local] > cursor ? target[local] : previous[local]
        if (!peer) continue
        id = socket_id(local, peer)
        if (!id || (owner[local] && owner[local] != id)) continue
        # A hint proves outbound media only. Require new inbound traffic
        # on the very same socket and peer after the candidate was created.
        same = (previous[local] == peer && owner[local] == id)
        since = same ? started[local] : now
        direct = same && !unavailable && (active[local] || rx[local,peer,id])
        if (!direct && now-since > 12) continue
        candidates++
        print "flow", local, peer, id, direct, since
        if (!direct) continue
        rules[++total] = "pass out quick " family(host(local)) " proto udp from " host(local) " port " port(local) " to " host(peer) " port " port(peer) " no state"
    }
    print "--"
    for (i=1; i<=total; i++) print rules[i]
}
