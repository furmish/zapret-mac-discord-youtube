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
TMP=$(/usr/bin/mktemp -d /tmp/zapret-strategy-test.XXXXXX) || exit 1

if /usr/bin/pgrep -x utunws >/dev/null 2>&1; then ORIGINAL_RUNNING=1; fi

restore() {
    trap - EXIT INT TERM HUP
    set_progress 'Восстановление настроек'
    printf '%s\n' "$ORIGINAL_STRATEGY" | write_user_file "$DATA_ROOT/selected-strategy"
    printf '%s\n' "$ORIGINAL_IPSET" | write_user_file "$DATA_ROOT/ipset-mode"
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
    if [ "$STATUS" -eq 0 ] && [ "$CODE" != 000 ]; then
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
    if [ "$STATUS" -eq 0 ] && [ "$CODE" != 000 ]; then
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
    if [ "$STATUS" -eq 0 ] && [ "$CODE" != 000 ] &&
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

wait_for_engine() {
    OLD_PID=$1
    I=0
    while [ "$I" -lt 80 ]; do
        if cancel_requested; then return 2; fi
        NEW_PID=$(/usr/bin/pgrep -x utunws 2>/dev/null | /usr/bin/head -1)
        if [ -n "$NEW_PID" ] && [ "$NEW_PID" != "$OLD_PID" ] && /sbin/ifconfig utun50 >/dev/null 2>&1 && /sbin/pfctl -a com.apple/zapret-macos -sr 2>/dev/null | /usr/bin/grep -q route-to; then
            return 0
        fi
        I=$((I + 1))
        sleep 0.1
    done
    return 1
}

start_strategy() {
    STRATEGY=$1
    OLD_PID=$(/usr/bin/pgrep -x utunws 2>/dev/null | /usr/bin/head -1)
    printf '%s\n' "$STRATEGY" | write_user_file "$DATA_ROOT/selected-strategy" || return 1
    printf 'any\n' | write_user_file "$DATA_ROOT/ipset-mode" || return 1
    if [ "$INSTALLED" -eq 0 ]; then
        if ! "$SOURCE/install.sh" "$SOURCE" "$DATA_ROOT" >"$TMP/install.log" 2>&1; then return 1; fi
        INSTALLED=1
    else
        if ! "$BASE/restart.sh" >"$TMP/restart.log" 2>&1; then return 1; fi
    fi
    wait_for_engine "$OLD_PID"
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

TLS13=0
INDEX=0
while IFS= read -r HOST; do
    INDEX=$((INDEX + 1))
    [ -s "$TMP/selected-$INDEX" ] || continue
    IP=$(/usr/bin/awk -F "$(printf '\t')" '{print $3}' "$TMP/selected-$INDEX")
    tls13_test "$HOST" "$IP" "$TMP/tls13-probe"
    if [ "$(/usr/bin/awk -F "$(printf '\t')" '{print $1}' "$TMP/tls13-probe")" = OK ]; then
        TLS13=1
        break
    fi
done <<EOF
$TARGETS
EOF

{
    /bin/date '+%Y-%m-%d %H:%M:%S %z'
    if [ "$TLS13" -eq 1 ]; then printf 'TLS1.3: yes\n'; else printf 'TLS1.3: no\n'; fi
    printf '\nIP:\n'
} | append_report

INDEX=0
printf '%s\n' "$TARGETS" | while IFS= read -r HOST; do
    INDEX=$((INDEX + 1))
    if [ -s "$TMP/selected-$INDEX" ]; then
        OLD_IFS=$IFS
        IFS="$(printf '\t')"
        set -- $(/bin/cat "$TMP/selected-$INDEX")
        IFS=$OLD_IFS
        RANK=$1
        CONNECT=$2
        IP=$3
        case "$RANK" in
            0) STATE='ok' ;;
            1) STATE='tcp' ;;
            *) STATE='timeout' ;;
        esac
        printf '%-30s %-15s %s\n' "$HOST" "$IP" "$STATE" | append_report
        printf '1\n' >"$TMP/available-$INDEX"
    else
        printf '%-30s -\n' "$HOST" | append_report
    fi
done
AVAILABLE_COUNT=$(/bin/ls "$TMP"/available-* 2>/dev/null | /usr/bin/wc -l | /usr/bin/tr -d ' ')

BEST_SCORE=-1
BEST_TLS=-1
BEST_NAMES=''
STRATEGY_NUMBER=0
STRATEGY_TOTAL=$(/usr/bin/wc -l <"$SOURCE/strategies.tsv" | /usr/bin/tr -d ' ')
MAX_TOTAL=$((AVAILABLE_COUNT * (3 + TLS13)))
TAB=$(printf '\t')
if [ "$AVAILABLE_COUNT" -eq 0 ]; then
    printf 'Нет доступных IP\n' | append_report
fi
while IFS="$TAB" read -r STRATEGY_ID STRATEGY_NAME; do
    [ -n "$STRATEGY_ID" ] || continue
    [ "$AVAILABLE_COUNT" -gt 0 ] || break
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
    INDEX=0
    while IFS= read -r HOST; do
        INDEX=$((INDEX + 1))
        [ -s "$TMP/available-$INDEX" ] || continue
        IP=$(/usr/bin/awk -F "$TAB" '{print $3}' "$TMP/selected-$INDEX")
        ping_test "$IP" "$RESULT_DIR/$INDEX-ping" &
        curl_test http "$HOST" "$IP" "$RESULT_DIR/$INDEX-http" &
        curl_test tls12 "$HOST" "$IP" "$RESULT_DIR/$INDEX-tls12" &
        if [ "$TLS13" -eq 1 ]; then tls13_test "$HOST" "$IP" "$RESULT_DIR/$INDEX-tls13" & fi
    done <<EOF
$TARGETS
EOF
    wait
    if cancel_requested; then CANCELLED=1; break; fi
    SCORE=0
    TLS_SCORE=0
    TOTAL=0
    PING_OK=0
    HTTP_OK=0
    TLS12_OK=0
    TLS13_OK=0
    INDEX=0
    while IFS= read -r HOST; do
        INDEX=$((INDEX + 1))
        [ -s "$TMP/available-$INDEX" ] || continue
        IP=$(/usr/bin/awk -F "$TAB" '{print $3}' "$TMP/selected-$INDEX")
        PING=$(/usr/bin/awk -F "$TAB" '{print $1}' "$RESULT_DIR/$INDEX-ping")
        HTTP=$(/usr/bin/awk -F "$TAB" '{print $1}' "$RESULT_DIR/$INDEX-http")
        TLS12_RESULT=$(/usr/bin/awk -F "$TAB" '{print $1}' "$RESULT_DIR/$INDEX-tls12")
        TLS13_RESULT='N/A'
        if [ "$TLS13" -eq 1 ]; then TLS13_RESULT=$(/usr/bin/awk -F "$TAB" '{print $1}' "$RESULT_DIR/$INDEX-tls13"); fi
        TOTAL=$((TOTAL + 3 + TLS13))
        if [ "$PING" = OK ]; then SCORE=$((SCORE + 1)); PING_OK=$((PING_OK + 1)); fi
        if [ "$HTTP" = OK ]; then SCORE=$((SCORE + 1)); HTTP_OK=$((HTTP_OK + 1)); fi
        if [ "$TLS12_RESULT" = OK ]; then SCORE=$((SCORE + 1)); TLS_SCORE=$((TLS_SCORE + 1)); TLS12_OK=$((TLS12_OK + 1)); fi
        if [ "$TLS13_RESULT" = OK ]; then SCORE=$((SCORE + 1)); TLS_SCORE=$((TLS_SCORE + 1)); TLS13_OK=$((TLS13_OK + 1)); fi
    done <<EOF
$TARGETS
EOF
    if [ "$TLS13" -eq 1 ]; then TLS13_TEXT="$TLS13_OK/$AVAILABLE_COUNT"; else TLS13_TEXT='-'; fi
    ROW=$(printf '%-34s %7s %7s %7s %7s %7s' "$STRATEGY_NAME" "$SCORE/$TOTAL" "$PING_OK/$AVAILABLE_COUNT" "$HTTP_OK/$AVAILABLE_COUNT" "$TLS12_OK/$AVAILABLE_COUNT" "$TLS13_TEXT")
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$SCORE" "$TLS_SCORE" "$STRATEGY_NUMBER" "$STRATEGY_ID" "$TOTAL" "$ROW" >>"$TMP/table"
    if [ "$SCORE" -gt "$BEST_SCORE" ] || { [ "$SCORE" -eq "$BEST_SCORE" ] && [ "$TLS_SCORE" -gt "$BEST_TLS" ]; }; then
        BEST_SCORE=$SCORE
        BEST_TLS=$TLS_SCORE
        BEST_NAMES=$STRATEGY_NAME
    elif [ "$SCORE" -eq "$BEST_SCORE" ] && [ "$TLS_SCORE" -eq "$BEST_TLS" ]; then
        BEST_NAMES="$BEST_NAMES, $STRATEGY_NAME"
    fi
done <"$SOURCE/strategies.tsv"

if [ -s "$TMP/table" ]; then
    {
        printf '\nРейтинг (от лучшей к худшей):\n'
        printf '%-34s %7s %7s %7s %7s %7s\n' 'Strategy' 'Score' 'Ping' 'HTTP' 'TLS1.2' 'TLS1.3'
        /usr/bin/sort -t "$TAB" -k1,1nr -k2,2nr -k3,3n "$TMP/table" | /usr/bin/cut -f6-
    } | append_report
    # Машиночитаемый порядок для меню приложения: id, score, total.
    /usr/bin/sort -t "$TAB" -k1,1nr -k2,2nr -k3,3n "$TMP/table" |
        /usr/bin/awk -F "$TAB" '{ print $4 "\t" $1 "\t" $5 }' |
        write_user_file "$RANKING" || true
fi
if [ -s "$TMP/errors" ]; then
    /usr/bin/cat "$TMP/errors" | append_report
fi

if [ "$CANCELLED" -eq 1 ] || cancel_requested; then
    printf '\nОстановлено\n' | append_report
elif [ "$BEST_SCORE" -ge 0 ]; then
    printf '\nЛучшая: %s (%s/%s)\n' "$BEST_NAMES" "$BEST_SCORE" "$MAX_TOTAL" | append_report
else
    printf '\nЛучшая: не определена\n' | append_report
fi
printf 'Готово\n'
