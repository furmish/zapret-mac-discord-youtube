# First file: fixed-size hints from the unprivileged engine. Second: macOS
# previous rules followed by netstat -anlv -p udp. Discord voice sockets are
# normally unconnected, so netstat only proves that the local port is still
# in use. The tuple itself must come from a current hint or from a rule that
# is already installed. The engine cannot supply PF syntax, an interface or
# a port range.
FILENAME == ARGV[1] {
    if (NF == 3 && $1 ~ /^[0-9]+$/ && $1 <= now && now - $1 <= 8) {
        key = $2 SUBSEP $3
        if (!(key in hint)) {
            hint[key] = 1
            order[++hints] = key
        }
    }
    next
}
$1 == "pass" {
    active[$0] = 1
    active_order[++rules] = $0
    next
}
($1 == "udp4" || $1 == "udp6" || $1 == "udp46") {
    port = $4
    sub(/^.*[.:]/, "", port)
    if (port ~ /^[1-9][0-9]*$/ && port + 0 <= 65535) sockets[port] = 1
}
END {
    for (i = 1; i <= hints; i++) {
        split(order[i], pair, SUBSEP)
        src = pair[1]; dst = pair[2]
        sport = src; sub(/^.*\./, "", sport); sub(/\.[0-9]+$/, "", src)
        dport = dst; sub(/^.*\./, "", dport); sub(/\.[0-9]+$/, "", dst)
        if (sport !~ /^[1-9][0-9]*$/ || sport + 0 > 65535) continue
        if (dport !~ /^[1-9][0-9]*$/ || dport + 0 > 65535) continue
        if (src ~ /^([0-9]+\.){3}[0-9]+$/) {
            if (dst !~ /^([0-9]+\.){3}[0-9]+$/) continue
            family = "inet"
        } else if (src ~ /^[0-9a-fA-F:.]+$/ && dst ~ /^[0-9a-fA-F:.]+$/) {
            family = "inet6"
        } else continue
        if (!(sport in sockets)) continue
        fresh[sport] = 1
        rule = "pass out quick " family " proto udp from " src " port " sport " to " dst " port " dport " no state"
        if (!seen[rule]++ && emitted < 64) {
            print rule
            emitted++
        }
    }
    # Without a fresh hint a still-open socket keeps its previous direct rule.
    # A fresh hint for the same local port replaces the old destination; a
    # closed socket drops the rule.
    for (i = 1; i <= rules; i++) {
        rule = active_order[i]
        if (rule in seen) continue
        if (split(rule, f, " ") != 16) continue
        if (f[2] != "out" || f[3] != "quick" || (f[4] != "inet" && f[4] != "inet6") ||
            f[5] != "proto" || f[6] != "udp" || f[7] != "from" || f[9] != "port" ||
            f[11] != "to" || f[13] != "port" || f[15] != "no" || f[16] != "state") continue
        sport = f[10]
        if ((sport in fresh) || !(sport in sockets)) continue
        if (emitted++ < 64) print rule
    }
}
