# First file: fixed-size hints from the unprivileged engine. Second: macOS
# previous rules followed by netstat -anlv -p tcp. Only established tuples can appear
# in a rule. The engine cannot supply PF syntax, an interface or a port range.
FILENAME == ARGV[1] {
    if (NF == 3 && $1 ~ /^[0-9]+$/ && $1 <= now && now - $1 <= 8)
        recent[$2, $3] = 1
    next
}
$1 == "pass" { active[$0] = 1; next }
($1 == "tcp4" || $1 == "tcp6") && $6 == "ESTABLISHED" && $5 ~ /\.443$/ {
    if ($8 !~ /^[0-9]+$/ || $8 + 0 < 16384) next
    src = $4
    dst = $5
    port = src
    sub(/^.*\./, "", port)
    if (port !~ /^[1-9][0-9]*$/ || port + 0 > 65535) next
    sub(/\.[0-9]+$/, "", src)
    sub(/\.443$/, "", dst)
    if ($1 == "tcp4") {
        if (src !~ /^([0-9]+\.){3}[0-9]+$/ || dst !~ /^([0-9]+\.){3}[0-9]+$/) next
        family = "inet"
    } else {
        if (src !~ /^[0-9a-fA-F:]+$/ || dst !~ /^[0-9a-fA-F:]+$/) next
        family = "inet6"
    }
    rule = "pass out quick " family " proto tcp from " src " port " port " to " dst " port 443 flags A/SA no state"
    if ((($4, $5) in recent || rule in active) && !seen[rule]++ && emitted < 64) {
        print rule
        emitted++
    }
}
