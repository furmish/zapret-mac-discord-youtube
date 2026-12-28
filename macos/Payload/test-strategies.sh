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
TEST_MODE=${5:-full}
case "$TEST_MODE" in quick|full) ;; *) exit 1 ;; esac
OVERRIDE=/var/run/zapret-macos.test
VOICE_AUDIT_DISABLED=0
VOICE_AUDIT_REASON=''
PHYS_IFACE=''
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

ORIGINAL_IPSET=$(run_user /bin/cat "$DATA_ROOT/ipset-mode" 2>/dev/null | /usr/bin/tr -d '[:space:]' || true)
ORIGINAL_GAME_FILTER=$(run_user /bin/cat "$DATA_ROOT/game-filter" 2>/dev/null || true)
. "$SOURCE/network.sh"
if ! read_route || ! read_link "$route_iface"; then
    echo 'Для теста стратегий подключитесь к сети без VPN.' >&2
    exit 1
fi
PHYS_IFACE=$route_iface
TMP=$(/usr/bin/mktemp -d /tmp/zapret-strategy-test.XXXXXX) || exit 1

if /bin/launchctl print system/io.github.furmish.zapretmac >/dev/null 2>&1; then ORIGINAL_RUNNING=1; fi

# Only the root-owned transient file changes. Never overwrite user settings.
set_override() {
    /bin/rm -f "$OVERRIDE.applied" || return 1
    (umask 077; printf '%s %s %s\n' "$$" "$1" "$2" >"$OVERRIDE.tmp") &&
        /bin/mv -f "$OVERRIDE.tmp" "$OVERRIDE"
}

restore() {
    trap - EXIT INT TERM HUP
    set_progress 'Восстановление настроек'
    /bin/rm -f "$OVERRIDE" "$OVERRIDE.tmp" "$OVERRIDE.applied"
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

trap restore EXIT
trap 'exit 1' INT TERM HUP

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
        /^--name="discord_voice"$/ { inblock = 1; cfilter = ""; next }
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
        NEW_PID=$(/bin/cat /var/run/zapret-macos.engine.pid 2>/dev/null)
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
    wait_for_engine "$OLD_PID" && /usr/bin/cmp -s "$OVERRIDE" "$OVERRIDE.applied"
}

start_strategy() {
    OLD_PID=$(/bin/cat /var/run/zapret-macos.engine.pid 2>/dev/null)
    set_override "$1" normal || return 1
    start_engine "$OLD_PID"
}

restart_engine() {
    OLD_PID=$(/bin/cat /var/run/zapret-macos.engine.pid 2>/dev/null)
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
            if [ "$TEST_MODE" = full ] && [ "$VOICE_GF_OVERLAP" -eq 0 ] && [ "${ORIGINAL_IPSET:-none}" != none ]; then
                # The normal audit overlaps HTTP/TLS. Changing Game Filter
                # or restarting the engine must wait for every domain probe.
                wait
                if cancel_requested; then return 0; fi
                # Force Game Filter UDP to overlap the voice ports. run.sh
                # renders the profile only on restart, so the engine has to
                # be restarted before the second audit.
                if ! set_override "$STRATEGY_ID" overlap; then
                    VOICE_RESULT='n/a'
                    VOICE_FLAG=1
                    VOICE_DETAIL='Не удалось подготовить тест Game Filter'
                    return 0
                fi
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
                    return 0
                else
                    VOICE_RESULT='FAIL'
                    VOICE_FLAG=2
                    VOICE_DETAIL='Game Filter UDP: не удалось перезапустить движок'
                fi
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
    if [ "$TEST_MODE" = quick ]; then printf 'Быстрый поиск по текущим настройкам\n'; fi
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

TARGET_COUNT=$INDEX
BEST_PRIORITY=-1
BEST_SCORE=-1
BEST_TLS=-1
BEST_NAMES=''
STRATEGY_NUMBER=0
STRATEGY_TOTAL=$(/usr/bin/wc -l <"$SOURCE/strategies.tsv" | /usr/bin/tr -d ' ')
MAX_TOTAL=$((AVAILABLE_COUNT * (2 + TLS13)))
VOICE_GF_OVERLAP=0
if game_filter_udp_covers_voice; then VOICE_GF_OVERLAP=1; fi
if [ "$AVAILABLE_COUNT" -eq 0 ]; then
    printf 'Нет доступных IP\nЛучшая: не определена\n' | append_report
    exit 0
fi
# Only trusted strategy IDs from the bundled catalogue may be run.
if [ "$TEST_MODE" = quick ]; then
    run_user /usr/bin/head -n 5 "$RANKING" >"$TMP/leaders" 2>/dev/null || :
else
    : >"$TMP/leaders"
fi
/usr/bin/awk -F "$TAB" '
    FILENAME == ARGV[1] { leaders[++n]=$1; next }
    { rows[++count]=$0; by_id[$1]=$0 }
    END {
        for (i=1;i<=n;i++) if (leaders[i] in by_id && !seen[by_id[leaders[i]]]++) print by_id[leaders[i]]
        for (i=1;i<=count;i++) if (!seen[rows[i]]++) print rows[i]
    }' "$TMP/leaders" "$SOURCE/strategies.tsv" >"$TMP/order" || exit 1
PING_STARTED=0
while IFS="$TAB" read -r STRATEGY_ID STRATEGY_NAME; do
    [ -n "$STRATEGY_ID" ] || continue
    if cancel_requested; then CANCELLED=1; break; fi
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
        if [ "$PING_STARTED" = 0 ]; then ping_test "$IP" "$TMP/$INDEX-ping" & fi
        curl_test http "$HOST" "$IP" "$RESULT_DIR/$INDEX-http" &
        curl_test tls12 "$HOST" "$IP" "$RESULT_DIR/$INDEX-tls12" &
        if [ "$TLS13" -eq 1 ]; then tls13_test "$HOST" "$IP" "$RESULT_DIR/$INDEX-tls13" & fi
    done <"$TMP/targets"
    PING_STARTED=1
    # The voice audit only captures UDP to its own destination and port.
    if ! cancel_requested; then voice_audit_for_strategy "$RESULT_DIR"; fi
    wait
    if cancel_requested; then CANCELLED=1; break; fi
    HTTPS_OK=0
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
        IFS="$TAB" read -r PING _rest <"$TMP/$INDEX-ping" || PING=FAIL
        IFS="$TAB" read -r HTTP _rest <"$RESULT_DIR/$INDEX-http" || HTTP=FAIL
        IFS="$TAB" read -r TLS12_RESULT _rest <"$RESULT_DIR/$INDEX-tls12" || TLS12_RESULT=FAIL
        TLS13_RESULT='-'
        if [ "$TLS13" -eq 1 ]; then
            IFS="$TAB" read -r TLS13_RESULT _rest <"$RESULT_DIR/$INDEX-tls13" || TLS13_RESULT=FAIL
        fi
        HTTPS=FAIL
        if [ "$TLS12_RESULT" = OK ] || [ "$TLS13_RESULT" = OK ]; then HTTPS=OK; HTTPS_OK=$((HTTPS_OK + 1)); fi
        printf '%-30s %-8s %-6s %-6s %-7s %s\n' "$HOST" "$HTTPS" "$PING" "$HTTP" "$TLS12_RESULT" "$TLS13_RESULT"
        TOTAL=$((TOTAL + 2 + TLS13))
        if [ "$PING" = OK ]; then PING_OK=$((PING_OK + 1)); fi
        if [ "$HTTP" = OK ]; then SCORE=$((SCORE + 1)); HTTP_OK=$((HTTP_OK + 1)); fi
        if [ "$TLS12_RESULT" = OK ]; then SCORE=$((SCORE + 1)); TLS_SCORE=$((TLS_SCORE + 1)); TLS12_OK=$((TLS12_OK + 1)); fi
        if [ "$TLS13_RESULT" = OK ]; then SCORE=$((SCORE + 1)); TLS_SCORE=$((TLS_SCORE + 1)); TLS13_OK=$((TLS13_OK + 1)); fi
    done <"$TMP/targets" >"$RESULT_DIR/domains"
    if [ "$TLS13" -eq 1 ]; then TLS13_TEXT="$TLS13_OK/$AVAILABLE_COUNT"; else TLS13_TEXT='-'; fi
    if cancel_requested; then CANCELLED=1; break; fi
    ROW=$(printf '%-34s %-5s %7s %7s %7s %7s %7s' "$STRATEGY_NAME" "$VOICE_RESULT" "$SCORE/$TOTAL" "$PING_OK/$AVAILABLE_COUNT" "$HTTP_OK/$AVAILABLE_COUNT" "$TLS12_OK/$AVAILABLE_COUNT" "$TLS13_TEXT")
    # In quick mode prioritize the number of domains with working HTTPS.
    PRIORITY=$SCORE
    if [ "$TEST_MODE" = quick ]; then PRIORITY=$((HTTPS_OK * (MAX_TOTAL + 1) + SCORE)); fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$PRIORITY" "$TLS_SCORE" "$STRATEGY_NUMBER" "$STRATEGY_ID" "$TOTAL" "$VOICE_FLAG" "$SCORE" "$ROW" >>"$TMP/table"
    printf '%s\t%s\t%s\n' "$STRATEGY_NAME" "$VOICE_RESULT" "$VOICE_DETAIL" >>"$TMP/voice-lines"
    if [ "$VOICE_FLAG" -eq 0 ] && [ "$AVAILABLE_COUNT" -gt 0 ]; then
        if [ "$PRIORITY" -gt "$BEST_PRIORITY" ] || { [ "$PRIORITY" -eq "$BEST_PRIORITY" ] && [ "$TLS_SCORE" -gt "$BEST_TLS" ]; }; then
            BEST_PRIORITY=$PRIORITY
            BEST_SCORE=$SCORE
            BEST_TLS=$TLS_SCORE
            BEST_NAMES=$STRATEGY_NAME
            BEST_NAME=$STRATEGY_NAME
            BEST_DOMAINS="$RESULT_DIR/domains"
        elif [ "$PRIORITY" -eq "$BEST_PRIORITY" ] && [ "$TLS_SCORE" -eq "$BEST_TLS" ]; then
            BEST_NAMES="$BEST_NAMES, $STRATEGY_NAME"
        fi
    fi
    if [ "$TEST_MODE" = quick ] && [ "$VOICE_FLAG" = 0 ] &&
       [ "$HTTPS_OK" = "$AVAILABLE_COUNT" ] && [ "$AVAILABLE_COUNT" = "$TARGET_COUNT" ]; then
        break
    fi
done <"$TMP/order"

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
    /usr/bin/sort -t "$TAB" -k6,6n -k1,1nr -k2,2nr -k3,3n "$TMP/table" >"$TMP/sorted" || exit 1
    {
        printf '\nРейтинг проверенных стратегий (Ping справочно, без баллов)\n'
        printf '%-34s %-5s %7s %7s %7s %7s %7s\n' 'Strategy' 'Voice' 'Score' 'Ping' 'HTTP' 'TLS1.2' 'TLS1.3'
        /usr/bin/cut -f8- "$TMP/sorted"
    } | append_report
    if [ "$TEST_MODE" = full ] && [ "$BEST_SCORE" -ge 0 ] && [ "$CANCELLED" = 0 ] && ! cancel_requested; then
        /usr/bin/awk -F "$TAB" '$6 == 0 && $5 > 0 { print $4 "\t" $7 "\t" $5 }' "$TMP/sorted" >"$TMP/ranking"
        # Publish in one rename on the user's filesystem, with user privileges.
        stage=$(run_user /usr/bin/mktemp "$RANKING.XXXXXXXX") || exit 1
        if ! write_user_file "$stage" <"$TMP/ranking" || cancel_requested ||
           ! run_user /bin/mv -f "$stage" "$RANKING"; then
            run_user /bin/rm -f "$stage"
        fi
    fi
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
