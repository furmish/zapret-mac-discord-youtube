#!/bin/sh
set -u

SOURCE=$1
DATA_ROOT=$2
TEST_UID=$3
TEST_GID=$4
BASE='/Library/Application Support/ZapretMac'
REPORT="$DATA_ROOT/strategy-test.txt"
PROGRESS="$DATA_ROOT/strategy-test-progress"
CANCEL="$DATA_ROOT/strategy-test-cancel"
RANKING="$DATA_ROOT/strategy-ranking.txt"
ORIGINAL_RUNNING=0
INSTALLED=0
CANCELLED=0
VOICE_AUDIT_IP='66.22.176.254'
VOICE_AUDIT_PORT='50000'
VOICE_AUDIT_PORTS='1024-65535'
VOICE_AUDIT_DISABLED=0
VOICE_AUDIT_REASON=''
PHYS_IFACE=''
GAME_FILTER_DIRTY=0
TAB=$(printf '\t')

case "$DATA_ROOT" in
    /Users/*/'Library/Application Support/ZapretMac') ;;
    *) exit 1 ;;
esac
case "$TEST_UID:$TEST_GID" in
    *[!0-9:]*|:|*:|:*) exit 1 ;;
esac

if [ "$TEST_UID" -eq 0 ]; then exit 1; fi

run_user() {
    /usr/bin/sudo -u "#$TEST_UID" -H "$@"
}

write_user_file() {
    run_user /usr/bin/tee "$1" >/dev/null
}

append_report() {
    run_user /usr/bin/tee -a "$REPORT" >/dev/null
}

ORIGINAL_STRATEGY=$(run_user /bin/cat "$DATA_ROOT/selected-strategy" 2>/dev/null | /usr/bin/tr -d '[:space:]' || true)
ORIGINAL_IPSET=$(run_user /bin/cat "$DATA_ROOT/ipset-mode" 2>/dev/null | /usr/bin/tr -d '[:space:]' || true)
ORIGINAL_GAME_FILTER_PRESENT=0
ORIGINAL_GAME_FILTER=''
if [ -f "$DATA_ROOT/game-filter" ]; then
    ORIGINAL_GAME_FILTER_PRESENT=1
    ORIGINAL_GAME_FILTER=$(run_user /bin/cat "$DATA_ROOT/game-filter" 2>/dev/null || true)
fi
ORIGINAL_GAME_UDP_PRESENT=0
ORIGINAL_GAME_UDP=''
if [ -f "$DATA_ROOT/game-ports-udp" ]; then
    ORIGINAL_GAME_UDP_PRESENT=1
    ORIGINAL_GAME_UDP=$(run_user /bin/cat "$DATA_ROOT/game-ports-udp" 2>/dev/null || true)
fi
. "$SOURCE/network.sh"
if ! read_route || ! read_link "$route_iface"; then
    echo 'Для теста стратегий подключитесь к сети без VPN.' >&2
    exit 1
fi
PHYS_IFACE=$route_iface
TMP=$(/usr/bin/mktemp -d /tmp/zapret-strategy-test.XXXXXX) || exit 1

if /bin/launchctl print system/io.github.furmish.zapretmac >/dev/null 2>&1; then ORIGINAL_RUNNING=1; fi

restore_game_filter() {
    if [ "$ORIGINAL_GAME_FILTER_PRESENT" -eq 1 ]; then
        printf '%s\n' "$ORIGINAL_GAME_FILTER" | write_user_file "$DATA_ROOT/game-filter" || true
    else
        run_user /bin/rm -f "$DATA_ROOT/game-filter" || true
    fi
    if [ "$ORIGINAL_GAME_UDP_PRESENT" -eq 1 ]; then
        printf '%s\n' "$ORIGINAL_GAME_UDP" | write_user_file "$DATA_ROOT/game-ports-udp" || true
    else
        run_user /bin/rm -f "$DATA_ROOT/game-ports-udp" || true
    fi
    GAME_FILTER_DIRTY=0
}

restore() {
    trap - EXIT INT TERM HUP
    set_progress 'Восстановление настроек'
    printf '%s\n' "$ORIGINAL_STRATEGY" | write_user_file "$DATA_ROOT/selected-strategy"
    restore_game_filter
    # Stop/Quit requests should not start a fresh engine during teardown.
    if [ -f "$CANCEL" ] && [ "$(run_user /usr/bin/head -c 4 "$CANCEL" 2>/dev/null)" = stop ]; then
        ORIGINAL_RUNNING=0
    fi
    if [ "$ORIGINAL_RUNNING" -eq 1 ]; then
        if [ "$INSTALLED" -eq 1 ]; then
            "$BASE/restart.sh" >/dev/null 2>&1 || true
        else
            "$SOURCE/install.sh" "$SOURCE" "$DATA_ROOT" >/dev/null 2>&1 || true
        fi
    else
        "$SOURCE/stop.sh" >/dev/null 2>&1 || true
    fi
    run_user /bin/rm -f "$PROGRESS" "$CANCEL"
    /bin/rm -rf "$TMP"
}

trap restore EXIT INT TERM HUP

set_progress() {
    printf '%s\n' "$1" | write_user_file "$PROGRESS"
}

cancel_requested() {
    [ -e "$CANCEL" ]
}

# Only count a usable HTTP result. Authentication and not-found responses
# are valid for some API roots; block/error/rate-limit pages are not.
http_status_usable() {
    case "$1" in 2[0-9][0-9]|3[0-9][0-9]|401|404) return 0 ;; esac
    return 1
}

probe_direct() {
    HOST=$1
    IP=$2
    OUT=$3
    VALUE=$(run_user /usr/bin/curl --noproxy '*' --resolve "$HOST:443:$IP" --connect-timeout 2 --max-time 3 --tlsv1.2 --tls-max 1.2 --http1.1 -sS -o /dev/null -w '%{time_connect}\t%{http_code}\t%{time_total}' "https://$HOST/" 2>/dev/null)
    STATUS=$?
    OLD_IFS=$IFS
    IFS="$(printf '\t')"
    set -- $VALUE
    IFS=$OLD_IFS
    CONNECT=${1:-0}
    CODE=${2:-000}
    TOTAL=${3:-0}
    RANK=2
    if [ "$STATUS" -eq 0 ] && http_status_usable "$CODE"; then
        RANK=0
    elif /usr/bin/awk -v value="$CONNECT" 'BEGIN { exit !(value > 0) }'; then
        RANK=1
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$RANK" "$CONNECT" "$IP" "$CODE" "$TOTAL" >"$OUT"
}

doh_addresses() {
    host=$1
    server=$2
    addr=$3
    endpoint=$4
    json=$5
    run_user /usr/bin/curl -fsS --noproxy '*' --resolve "$server:443:$addr" \
        --connect-timeout 2 --max-time 5 -H 'Accept: application/dns-json' \
        "https://$server/$endpoint?name=$host&type=A" >"$json" 2>/dev/null || return 1
    [ "$(/usr/bin/plutil -extract Status raw "$json" 2>/dev/null)" = 0 ] || return 1
    n=0
    while [ "$n" -lt 64 ]; do
        type=$(/usr/bin/plutil -extract "Answer.$n.type" raw "$json" 2>/dev/null) || break
        if [ "$type" = 1 ]; then
            /usr/bin/plutil -extract "Answer.$n.data" raw "$json"
        fi
        n=$((n + 1))
    done
}

discover_target() {
    INDEX=$1
    HOST=$2
    DIR="$TMP/discovery-$INDEX"
    /bin/mkdir -p "$DIR"
    run_user /usr/bin/dig +time=1 +tries=1 +short "$HOST" A >"$DIR/system" 2>/dev/null &
    run_user /usr/bin/dig @1.1.1.1 +time=1 +tries=1 +short "$HOST" A >"$DIR/cloudflare" 2>/dev/null &
    run_user /usr/bin/dig @8.8.8.8 +time=1 +tries=1 +short "$HOST" A >"$DIR/google" 2>/dev/null &
    doh_addresses "$HOST" dns.google 8.8.8.8 resolve "$DIR/google.json" >"$DIR/google-https" &
    doh_addresses "$HOST" cloudflare-dns.com 1.1.1.1 dns-query "$DIR/cloudflare.json" >"$DIR/cloudflare-https" &
    wait
    /usr/bin/awk '/^([0-9]{1,3}\.){3}[0-9]{1,3}$/' "$DIR/system" "$DIR/cloudflare" "$DIR/google" "$DIR/google-https" "$DIR/cloudflare-https" 2>/dev/null | /usr/bin/sort -u >"$DIR/ips"
    NUMBER=0
    while IFS= read -r IP; do
        NUMBER=$((NUMBER + 1))
        probe_direct "$HOST" "$IP" "$DIR/probe-$NUMBER" &
    done <"$DIR/ips"
    wait
    if /bin/ls "$DIR"/probe-* >/dev/null 2>&1; then
        /bin/cat "$DIR"/probe-* | /usr/bin/sort -t "$(printf '\t')" -k1,1n -k2,2n >"$DIR/ranked"
        LINE=$(/usr/bin/awk -F "$(printf '\t')" '$1 < 2 { print; exit }' "$DIR/ranked")
        if [ -z "$LINE" ]; then
            # Прямого коннекта нет (SYN режут), но адрес есть: берём лучший
            # из разрешённых, чтобы стратегия проверялась и на такой цели,
            # а не выпадала из теста целиком.
            LINE=$(/usr/bin/awk -F "$(printf '\t')" 'NR == 1 { print }' "$DIR/ranked")
        fi
        if [ -n "$LINE" ]; then
            printf '%s\n' "$LINE" >"$TMP/selected-$INDEX"
        fi
    fi
}

curl_test() {
    KIND=$1
    HOST=$2
    IP=$3
    OUT=$4
    PORT=443
    URL="https://$HOST/"
    TLS_ARGS=''
    case "$KIND" in
        http)
            PORT=80
            URL="http://$HOST/"
            ;;
        tls12)
            TLS_ARGS='--tlsv1.2 --tls-max 1.2'
            ;;
    esac
    VALUE=$(run_user /usr/bin/curl --noproxy '*' --resolve "$HOST:$PORT:$IP" --connect-timeout 2 --max-time 4 --http1.1 $TLS_ARGS -sS -o /dev/null -w '%{http_code}\t%{time_total}' "$URL" 2>/dev/null)
    STATUS=$?
    OLD_IFS=$IFS
    IFS="$(printf '\t')"
    set -- $VALUE
    IFS=$OLD_IFS
    CODE=${1:-000}
    TIME=${2:-0}
    if [ "$STATUS" -eq 0 ] && http_status_usable "$CODE"; then
        printf 'OK\t%s\t%s\n' "$CODE" "$TIME" >"$OUT"
    else
        printf 'FAIL\t%s\t%s\t%s\n' "$CODE" "$TIME" "$STATUS" >"$OUT"
    fi
}

# curl's macOS SecureTransport backend answers --tlsv1.3 with exit code 4
# ("feature not built-in") even though it speaks TLS 1.3 when allowed.
# Ask for a range up to TLS 1.3 and check the protocol curl actually
# negotiated in its verbose output instead.
tls13_test() {
    HOST=$1
    IP=$2
    OUT=$3
    ERR="$OUT.stderr"
    VALUE=$(run_user /usr/bin/curl --noproxy '*' --resolve "$HOST:443:$IP" --connect-timeout 2 --max-time 4 \
        --tlsv1.2 --tls-max 1.3 --http1.1 -v -sS -o /dev/null \
        -w '%{http_code}\t%{time_total}' "https://$HOST/" 2>"$ERR")
    STATUS=$?
    OLD_IFS=$IFS
    IFS="$(printf '\t')"
    set -- $VALUE
    IFS=$OLD_IFS
    CODE=${1:-000}
    TIME=${2:-0}
    if [ "$STATUS" -eq 0 ] && http_status_usable "$CODE" &&
       /usr/bin/grep -q 'SSL connection using TLSv1\.3' "$ERR" 2>/dev/null; then
        printf 'OK\t%s\t%s\n' "$CODE" "$TIME" >"$OUT"
    else
        printf 'FAIL\t%s\t%s\t%s\n' "$CODE" "$TIME" "$STATUS" >"$OUT"
    fi
    /bin/rm -f "$ERR"
}

ping_test() {
    IP=$1
    OUT=$2
    if run_user /sbin/ping -n -c 1 -W 1000 "$IP" >/dev/null 2>&1; then
        printf 'OK\n' >"$OUT"
    else
        printf 'FAIL\n' >"$OUT"
    fi
}

# Calculate the exact sequence of known fake blobs for each discovery class, using
# the same two filters as the engine: the profile-level --payload= filter
# (stored on the Lua instance in C) and the per-call :payload= argument
# checked inside Lua (default "known"). The audit checks the exact ordering.
voice_fake_sequences() {
    /usr/bin/awk '
        function matches(cls, filter, neg, text, matched, n, items, i) {
            if (filter == "") return 1
            neg = 0
            text = filter
            if (substr(text, 1, 1) == "~") { neg = 1; text = substr(text, 2) }
            matched = 0
            n = split(text, items, ",")
            for (i = 1; i <= n; i++) {
                gsub(/[ \t]/, "", items[i])
                if (items[i] == "all" || items[i] == cls) { matched = 1; break }
                if (items[i] == "known" && cls != "unknown" && cls != "empty") { matched = 1; break }
            }
            return neg ? !matched : matched
        }
        BEGIN { inblock = 0; cfilter = ""; ipdisc = ""; stun = ""; invalid = 0 }
        /^--name="Discord Voice"$/ { inblock = 1; cfilter = ""; next }
        inblock && /^--new$/ { exit }
        inblock && /^--payload=/ {
            cfilter = substr($0, 11)
            next
        }
        inblock && /^--lua-desync=fake:/ {
            rest = substr($0, length("--lua-desync=fake:") + 1)
            n = split(rest, parts, ":")
            blob = ""
            rep = 1
            argp = ""
            for (i = 1; i <= n; i++) {
                if (parts[i] ~ /^blob=/) blob = substr(parts[i], 6)
                else if (parts[i] ~ /^repeats=/) rep = substr(parts[i], 9) + 0
                else if (parts[i] ~ /^payload=/) argp = substr(parts[i], 9)
            }
            if (argp == "") argp = "known"
            if (blob == "ACTIVE_DISCORD") code = "B"
            else if (blob == "stun") code = "S"
            else if (blob == "quic_google2") code = "Q"
            else if (blob == "quic_google3") code = "R"
            else { invalid = 1; next }
            sequence = ""
            for (j = 0; j < rep; j++) sequence = sequence code
            if (matches("discord_ip_discovery", cfilter) &&
                matches("discord_ip_discovery", argp)) ipdisc = ipdisc sequence
            if (matches("stun", cfilter) && matches("stun", argp)) stun = stun sequence
        }
        END { if (invalid || !inblock) exit 1; printf "%s %s\n", (ipdisc == "" ? "-" : ipdisc), (stun == "" ? "-" : stun) }
    ' "$1"
}

game_filter_udp_covers_voice() {
    MODE=$(printf '%s\n' "$ORIGINAL_GAME_FILTER" | /usr/bin/tr -d '[:space:]')
    case "$MODE" in
        udp|all) ;;
        *) return 1 ;;
    esac
    PORTS=$(/bin/sh "$SOURCE/game-ports.sh" "$DATA_ROOT/game-ports-udp" 2>/dev/null)  || return 1
    /usr/bin/awk -v port="$VOICE_AUDIT_PORT" -v list="$PORTS" 'BEGIN {
        n = split(list, items, ",")
        for (i = 1; i <= n; i++) {
            m = split(items[i], ends, "-")
            lo = ends[1] + 0
            hi = (m == 2 ? ends[2] + 0 : lo)
            if (port >= lo && port <= hi) exit 0
        }
        exit 1
    }' </dev/null
}

audit_voice_once() {
    OUT_FILE=$1
    IPDISC=$2
    STUN=$3
    [ "$IPDISC" = - ] && IPDISC=''
    [ "$STUN" = - ] && STUN=''
    VOICE_AUDIT_OUT=$("$BASE/bin/voice-audit" "$PHYS_IFACE" \
        "$VOICE_AUDIT_IP" "$VOICE_AUDIT_PORT" "$TEST_UID" "$TEST_GID" \
        "$BASE/bin/ACTIVE_DISCORD_UDP.bin" "$IPDISC" "$STUN" 2>"$OUT_FILE.err")
    VOICE_AUDIT_STATUS=$?
    if [ -s "$OUT_FILE.err" ]; then
        if [ -z "$VOICE_AUDIT_OUT" ]; then
            VOICE_AUDIT_OUT=$(/bin/cat "$OUT_FILE.err")
        else
            VOICE_AUDIT_OUT="$VOICE_AUDIT_OUT $(/bin/cat "$OUT_FILE.err")"
        fi
    fi
    printf '%s\n' "$VOICE_AUDIT_OUT" >"$OUT_FILE"
    VOICE_AUDIT_KIND='error'
    VOICE_AUDIT_DETAIL=$VOICE_AUDIT_OUT
    FIELD=$(printf '%s\n' "$VOICE_AUDIT_OUT" | /usr/bin/awk -F "$TAB" 'NR == 1 { print $1 }')
    DETAIL=$(printf '%s\n' "$VOICE_AUDIT_OUT" | /usr/bin/awk -F "$TAB" 'NR == 1 { if (NF > 1) print $2; else print "" }')
    case "$FIELD" in
        OK)
            if [ "$VOICE_AUDIT_STATUS" -eq 0 ]; then
                VOICE_AUDIT_KIND='ok'
                [ -n "$DETAIL" ] && VOICE_AUDIT_DETAIL=$DETAIL
            fi
            ;;
        FAIL)
            if [ "$VOICE_AUDIT_STATUS" -eq 1 ]; then
                VOICE_AUDIT_KIND='fail'
                [ -n "$DETAIL" ] && VOICE_AUDIT_DETAIL=$DETAIL
            fi
            ;;
        ERROR)
            [ -n "$DETAIL" ] && VOICE_AUDIT_DETAIL=$DETAIL
            ;;
    esac
    if [ -z "$VOICE_AUDIT_DETAIL" ]; then
        VOICE_AUDIT_DETAIL="код $VOICE_AUDIT_STATUS"
    fi
}

wait_for_engine() {
    OLD_PID=$1
    I=0
    while [ "$I" -lt 80 ]; do
        if cancel_requested; then return 2; fi
        if [ -s /var/run/zapret-macos.waiting ]; then
            echo 'Перехват приостановлен. Проверьте сеть и VPN.' >&2
            exit 1
        fi
        NEW_PID=$(/usr/bin/pgrep -x utunws 2>/dev/null | /usr/bin/head -1)
        if [ -n "$NEW_PID" ] && [ "$NEW_PID" != "$OLD_PID" ] && /bin/sh "$BASE/status.sh" >/dev/null 2>&1; then
            return 0
        fi
        I=$((I + 1))
        sleep 0.1
    done
    return 1
}

start_engine() {
    OLD_PID=$1
    if [ "$INSTALLED" -eq 0 ]; then
        if ! "$SOURCE/install.sh" "$SOURCE" "$DATA_ROOT" >"$TMP/install.log" 2>&1; then return 1; fi
        INSTALLED=1
    else
        if ! "$BASE/restart.sh" >"$TMP/restart.log" 2>&1; then return 1; fi
    fi
    wait_for_engine "$OLD_PID"
}

start_strategy() {
    STRATEGY=$1
    OLD_PID=$(/usr/bin/pgrep -x utunws 2>/dev/null | /usr/bin/head -1)
    printf '%s\n' "$STRATEGY" | write_user_file "$DATA_ROOT/selected-strategy" || return 1
    start_engine "$OLD_PID"
}

restart_engine() {
    OLD_PID=$(/usr/bin/pgrep -x utunws 2>/dev/null | /usr/bin/head -1)
    start_engine "$OLD_PID"
}

voice_audit_for_strategy() {
    RESULT_DIR=$1
    VOICE_RESULT='n/a'
    VOICE_DETAIL=''
    VOICE_FLAG=1
    if [ "$VOICE_AUDIT_DISABLED" -eq 1 ]; then
        VOICE_DETAIL=$VOICE_AUDIT_REASON
        return 0
    fi
    PHYS_IFACE=$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/interface:/{print $2; exit}')
    if ! COUNTS=$(voice_fake_sequences /var/run/zapret-macos.conf); then
        VOICE_DETAIL='не удалось вычислить ожидаемые пакеты профиля'
        return 0
    fi
    IFS=' ' read -r IPDISC_FAKES STUN_FAKES <<EOF
$COUNTS
EOF
    set_progress "Стратегия $STRATEGY_NUMBER/$STRATEGY_TOTAL: $STRATEGY_NAME (аудит голоса)"
    audit_voice_once "$RESULT_DIR/voice-normal" "$IPDISC_FAKES" "$STUN_FAKES"
    case "$VOICE_AUDIT_KIND" in
        ok)
            VOICE_RESULT='OK'
            VOICE_FLAG=0
            VOICE_DETAIL=$VOICE_AUDIT_DETAIL
            if [ "$VOICE_GF_OVERLAP" -eq 0 ] && [ "$ORIGINAL_IPSET" != none ]; then
                # The normal audit overlaps HTTP/TLS. Changing Game Filter
                # or restarting the engine must wait for every domain probe.
                wait
                if cancel_requested; then return 0; fi
                # Force Game Filter UDP to overlap the voice ports. run.sh
                # renders the profile only on restart, so the engine has to
                # be restarted before the second audit.
                if ! printf 'udp\n' | write_user_file "$DATA_ROOT/game-filter" ||
                   ! printf '%s\n' "$VOICE_AUDIT_PORTS" | write_user_file "$DATA_ROOT/game-ports-udp"; then
                    restore_game_filter
                    VOICE_AUDIT_DISABLED=1
                    VOICE_AUDIT_REASON='не удалось изменить настройки Game Filter для аудита'
                    VOICE_RESULT='n/a'
                    VOICE_FLAG=1
                    VOICE_DETAIL="$VOICE_DETAIL; $VOICE_AUDIT_REASON"
                    return 0
                fi
                GAME_FILTER_DIRTY=1
                set_progress "Стратегия $STRATEGY_NUMBER/$STRATEGY_TOTAL: $STRATEGY_NAME (голос + Game Filter UDP)"
                if restart_engine; then
                    audit_voice_once "$RESULT_DIR/voice-gf" "$IPDISC_FAKES" "$STUN_FAKES"
                    case "$VOICE_AUDIT_KIND" in
                        ok)
                            VOICE_DETAIL="$VOICE_DETAIL; Game Filter UDP: $VOICE_AUDIT_DETAIL"
                            ;;
                        fail)
                            VOICE_RESULT='FAIL'
                            VOICE_FLAG=2
                            VOICE_DETAIL="$VOICE_DETAIL; Game Filter UDP: $VOICE_AUDIT_DETAIL"
                            ;;
                        *)
                            VOICE_RESULT='n/a'
                            VOICE_FLAG=1
                            VOICE_DETAIL="$VOICE_DETAIL; Game Filter UDP: аудит недоступен: $VOICE_AUDIT_DETAIL"
                            ;;
                    esac
                elif cancel_requested; then
                    restore_game_filter
                    return 0
                else
                    VOICE_RESULT='FAIL'
                    VOICE_FLAG=2
                    VOICE_DETAIL='Game Filter UDP: не удалось перезапустить движок'
                fi
                restore_game_filter
            fi
            ;;
        fail)
            VOICE_RESULT='FAIL'
            VOICE_FLAG=2
            VOICE_DETAIL=$VOICE_AUDIT_DETAIL
            ;;
        *)
            VOICE_DETAIL="аудит голоса недоступен: $VOICE_AUDIT_DETAIL"
            printf '%-34s %s\n' "$STRATEGY_NAME" "$VOICE_DETAIL" >>"$TMP/errors"
            ;;
    esac
    return 0
}

TARGETS='discord.com
gateway.discord.gg
cdn.discordapp.com
updates.discord.com
www.youtube.com
youtu.be
i.ytimg.com
redirector.googlevideo.com
www.gstatic.com'

write_user_file "$REPORT" </dev/null || exit 1
run_user /bin/rm -f "$RANKING" 2>/dev/null || true
set_progress 'Подготовка'
"$SOURCE/stop.sh" >/dev/null 2>&1 || true
INDEX=0
while IFS= read -r HOST; do
    INDEX=$((INDEX + 1))
    discover_target "$INDEX" "$HOST" &
done <<EOF
$TARGETS
EOF
wait
if cancel_requested; then
    printf 'Остановлено\n' | append_report
    exit 0
fi

# Do not test remote TLS support before enabling the bypass. A DPI block
# during this probe would incorrectly disable TLS 1.3 for every strategy.
TLS13=0
if run_user /usr/bin/curl --tls-max 1.3 --version >/dev/null 2>&1; then TLS13=1; fi

{
    /bin/date '+%Y-%m-%d %H:%M:%S %z'
    if [ "$TLS13" -eq 1 ]; then printf 'TLS1.3: проверяется для каждой стратегии\n'; else printf 'TLS1.3: параметр недоступен в curl\n'; fi
    printf 'IPSet: %s\n' "${ORIGINAL_IPSET:-none}"
} | append_report

# Resolve once. Even an address unreachable without interception is
# eligible for every strategy. Keep the same target order in the report.
INDEX=0
AVAILABLE_COUNT=0
while IFS= read -r HOST; do
    INDEX=$((INDEX + 1))
    IP='-'
    if [ -s "$TMP/selected-$INDEX" ]; then
        IFS="$TAB" read -r _rank _connect IP _rest <"$TMP/selected-$INDEX"
        AVAILABLE_COUNT=$((AVAILABLE_COUNT + 1))
    fi
    printf '%s\t%s\t%s\n' "$INDEX" "$HOST" "$IP"
done >"$TMP/targets" <<EOF
$TARGETS
EOF

BEST_SCORE=-1
BEST_TLS=-1
BEST_NAMES=''
STRATEGY_NUMBER=0
STRATEGY_TOTAL=$(/usr/bin/wc -l <"$SOURCE/strategies.tsv" | /usr/bin/tr -d ' ')
MAX_TOTAL=$((AVAILABLE_COUNT * (3 + TLS13)))
VOICE_GF_OVERLAP=0
if game_filter_udp_covers_voice; then VOICE_GF_OVERLAP=1; fi
if [ "$AVAILABLE_COUNT" -eq 0 ]; then
    printf 'Нет доступных IP\n' | append_report
fi
while IFS="$TAB" read -r STRATEGY_ID STRATEGY_NAME; do
    [ -n "$STRATEGY_ID" ] || continue
    if cancel_requested; then CANCELLED=1; break; fi
    if [ "$GAME_FILTER_DIRTY" -eq 1 ]; then restore_game_filter; fi
    STRATEGY_NUMBER=$((STRATEGY_NUMBER + 1))
    set_progress "Стратегия $STRATEGY_NUMBER/$STRATEGY_TOTAL: $STRATEGY_NAME"
    RESULT_DIR="$TMP/results-$STRATEGY_NUMBER"
    /bin/mkdir -p "$RESULT_DIR"
    if ! start_strategy "$STRATEGY_ID"; then
        if cancel_requested; then CANCELLED=1; break; fi
        printf '%-34s %s\n' "$STRATEGY_NAME" 'ошибка запуска' >>"$TMP/errors"
        continue
    fi
    while IFS="$TAB" read -r INDEX HOST IP; do
        [ "$IP" != - ] || continue
        ping_test "$IP" "$RESULT_DIR/$INDEX-ping" &
        curl_test http "$HOST" "$IP" "$RESULT_DIR/$INDEX-http" &
        curl_test tls12 "$HOST" "$IP" "$RESULT_DIR/$INDEX-tls12" &
        if [ "$TLS13" -eq 1 ]; then tls13_test "$HOST" "$IP" "$RESULT_DIR/$INDEX-tls13" & fi
    done <"$TMP/targets"
    # The voice audit only captures UDP to its own destination and port.
    if ! cancel_requested; then voice_audit_for_strategy "$RESULT_DIR"; fi
    wait
    if cancel_requested; then CANCELLED=1; break; fi
    SCORE=0
    TLS_SCORE=0
    TOTAL=0
    PING_OK=0
    HTTP_OK=0
    TLS12_OK=0
    TLS13_OK=0
    while IFS="$TAB" read -r INDEX HOST IP; do
        if [ "$IP" = - ]; then
            printf '%-30s %-8s %-6s %-6s %-7s %s\n' "$HOST" 'NO DNS' - - - -
            continue
        fi
        IFS="$TAB" read -r PING _rest <"$RESULT_DIR/$INDEX-ping" || PING=FAIL
        IFS="$TAB" read -r HTTP _rest <"$RESULT_DIR/$INDEX-http" || HTTP=FAIL
        IFS="$TAB" read -r TLS12_RESULT _rest <"$RESULT_DIR/$INDEX-tls12" || TLS12_RESULT=FAIL
        TLS13_RESULT='-'
        if [ "$TLS13" -eq 1 ]; then
            IFS="$TAB" read -r TLS13_RESULT _rest <"$RESULT_DIR/$INDEX-tls13" || TLS13_RESULT=FAIL
        fi
        HTTPS=FAIL
        if [ "$TLS12_RESULT" = OK ] || [ "$TLS13_RESULT" = OK ]; then HTTPS=OK; fi
        printf '%-30s %-8s %-6s %-6s %-7s %s\n' "$HOST" "$HTTPS" "$PING" "$HTTP" "$TLS12_RESULT" "$TLS13_RESULT"
        TOTAL=$((TOTAL + 3 + TLS13))
        if [ "$PING" = OK ]; then SCORE=$((SCORE + 1)); PING_OK=$((PING_OK + 1)); fi
        if [ "$HTTP" = OK ]; then SCORE=$((SCORE + 1)); HTTP_OK=$((HTTP_OK + 1)); fi
        if [ "$TLS12_RESULT" = OK ]; then SCORE=$((SCORE + 1)); TLS_SCORE=$((TLS_SCORE + 1)); TLS12_OK=$((TLS12_OK + 1)); fi
        if [ "$TLS13_RESULT" = OK ]; then SCORE=$((SCORE + 1)); TLS_SCORE=$((TLS_SCORE + 1)); TLS13_OK=$((TLS13_OK + 1)); fi
    done <"$TMP/targets" >"$RESULT_DIR/domains"
    if [ "$TLS13" -eq 1 ]; then TLS13_TEXT="$TLS13_OK/$AVAILABLE_COUNT"; else TLS13_TEXT='-'; fi
    if cancel_requested; then CANCELLED=1; break; fi
    ROW=$(printf '%-34s %-5s %7s %7s %7s %7s %7s' "$STRATEGY_NAME" "$VOICE_RESULT" "$SCORE/$TOTAL" "$PING_OK/$AVAILABLE_COUNT" "$HTTP_OK/$AVAILABLE_COUNT" "$TLS12_OK/$AVAILABLE_COUNT" "$TLS13_TEXT")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SCORE" "$TLS_SCORE" "$STRATEGY_NUMBER" "$STRATEGY_ID" "$TOTAL" "$VOICE_FLAG" "$ROW" >>"$TMP/table"
    printf '%s\t%s\t%s\n' "$STRATEGY_NAME" "$VOICE_RESULT" "$VOICE_DETAIL" >>"$TMP/voice-lines"
    if [ "$VOICE_FLAG" -eq 0 ] && [ "$AVAILABLE_COUNT" -gt 0 ]; then
        if [ "$SCORE" -gt "$BEST_SCORE" ] || { [ "$SCORE" -eq "$BEST_SCORE" ] && [ "$TLS_SCORE" -gt "$BEST_TLS" ]; }; then
            BEST_SCORE=$SCORE
            BEST_TLS=$TLS_SCORE
            BEST_NAMES=$STRATEGY_NAME
            BEST_NAME=$STRATEGY_NAME
            BEST_DOMAINS="$RESULT_DIR/domains"
        elif [ "$SCORE" -eq "$BEST_SCORE" ] && [ "$TLS_SCORE" -eq "$BEST_TLS" ]; then
            BEST_NAMES="$BEST_NAMES, $STRATEGY_NAME"
        fi
    fi
done <"$SOURCE/strategies.tsv"

if [ "$CANCELLED" -eq 0 ] && ! cancel_requested && [ "$BEST_SCORE" -ge 0 ]; then
    {
        printf '\nЛучшая: %s (%s/%s)\n' "$BEST_NAMES" "$BEST_SCORE" "$MAX_TOTAL"
        printf '\nДоступность доменов — %s\n' "$BEST_NAME"
        printf '%-30s %-8s %-6s %-6s %-7s %s\n' Domain HTTPS Ping HTTP TLS1.2 TLS1.3
        /bin/cat "$BEST_DOMAINS"
        printf 'HTTPS OK — успешный запрос по TLS 1.2 или 1.3. NO DNS — адрес не найден. Прочерк — проверка не выполнялась.\n'
    } | append_report
fi

if [ -s "$TMP/table" ]; then
    {
        printf '\nРейтинг (от лучшей к худшей):\n'
        printf '%-34s %-5s %7s %7s %7s %7s %7s\n' 'Strategy' 'Voice' 'Score' 'Ping' 'HTTP' 'TLS1.2' 'TLS1.3'
        /usr/bin/sort -t "$TAB" -k6,6n -k1,1nr -k2,2nr -k3,3n "$TMP/table" | /usr/bin/cut -f7-
    } | append_report
    # Машиночитаемый порядок для меню приложения: id, score, total.
    # Рекомендации в меню только для проверенных стратегий с HTTP/TLS целями.
    /usr/bin/sort -t "$TAB" -k6,6n -k1,1nr -k2,2nr -k3,3n "$TMP/table" |
        /usr/bin/awk -F "$TAB" '$6 == 0 && $5 > 0 { print $4 "\t" $1 "\t" $5 }' |
        write_user_file "$RANKING" || true
fi
if [ -s "$TMP/voice-lines" ]; then
    {
        printf '\nИсходящий синтетический аудит (не проверяет приём звука; цель %s:%s):\n' "$VOICE_AUDIT_IP" "$VOICE_AUDIT_PORT"
        if [ "$VOICE_AUDIT_DISABLED" -eq 1 ]; then
            printf '  %s\n' "${VOICE_AUDIT_REASON:-аудит не выполнялся}"
        fi
        /usr/bin/awk -F "$TAB" '{ printf "  %-34s %-5s %s\n", $1, $2, $3 }' "$TMP/voice-lines"
    } | append_report
fi
if [ -s "$TMP/errors" ]; then
    /usr/bin/cat "$TMP/errors" | append_report
fi

if [ "$CANCELLED" -eq 1 ] || cancel_requested; then
    printf '\nОстановлено\n' | append_report
elif [ "$BEST_SCORE" -lt 0 ] && [ "$AVAILABLE_COUNT" -gt 0 ]; then
    printf '\nЛучшая: не определена (ни одна стратегия не прошла аудит голоса)\n' | append_report
elif [ "$BEST_SCORE" -lt 0 ]; then
    printf '\nЛучшая: не определена\n' | append_report
fi
printf 'Готово\n'
