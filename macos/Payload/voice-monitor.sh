#!/bin/sh
# Passive metadata-only diagnostic for an actual call. No packets are sent and
# no packet payload, pcap file, DNS names or voice contents are saved.
set -u
BASE=$1
DATA_ROOT=$2
TEST_UID=$3
case "$DATA_ROOT" in /Users/*/'Library/Application Support/ZapretMac') ;; *) exit 1 ;; esac
case "$TEST_UID" in ''|*[!0-9]*|0) exit 1 ;; esac
REPORT="$DATA_ROOT/voice-monitor-D.txt"
CANCEL="$DATA_ROOT/voice-monitor-cancel"
RUNTIME='/Library/Application Support/ZapretMac'
TMP=$(/usr/bin/mktemp -d /private/tmp/zapret-voice-monitor.XXXXXX) || exit 1
CAPTURE_PID=''
FILTER_PID=''

finish_capture() {
    if [ -n "$CAPTURE_PID" ]; then
        kill -INT "$CAPTURE_PID" 2>/dev/null || true
        wait "$CAPTURE_PID" 2>/dev/null || true
        CAPTURE_PID=''
    fi
    if [ -n "$FILTER_PID" ]; then
        wait "$FILTER_PID" 2>/dev/null || echo 'Не удалось обработать заголовки UDP.' >>"$TMP/capture-errors"
        FILTER_PID=''
    fi
}
cleanup() {
    finish_capture
    /bin/rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Known voice endpoint ranges, plus historical ports. PKTAP metadata includes
# interface/direction so physical and utun copies can be compared. Other
# software sharing these ranges may appear; use Discord socket rows below to
# identify the actual peer. The process-specific view also covers other ports.
NETWORKS=$(/usr/bin/awk 'NF && $1 !~ /^#/ {printf " or net %s", $1}' "$BASE/discord-voice-ips.txt")
FILTER="udp and (portrange 19294-19344 or portrange 50000-50100$NETWORKS)"
# Only the header filter sees hex, over an in-memory pipe. Never redirect
# tcpdump -xx to a regular file, even when the filter exits early.
APP="$BASE/../../MacOS/ZapretMac"
/usr/bin/mkfifo -m 600 "$TMP/headers" || exit 1
"$APP" --voice-headers <"$TMP/headers" >"$TMP/packets" &
FILTER_PID=$!
/usr/sbin/tcpdump -i pktap,all -n -q -l -xx -s 256 -k ID -c 80000 "$FILTER" >"$TMP/headers" 2>"$TMP/capture-errors" &
CAPTURE_PID=$!
# Snapshot the installed child anchor, independently of the menu setting.
# PF counters belong to a rule generation, not necessarily this recording.
voice_snapshot() {
    at=$(/bin/date +%T)
    if ! rules=$(/sbin/pfctl -a com.apple/zapret-macos/voice -v -s rules 2>/dev/null); then
        printf 'PF-UNKNOWN %s\n' "$at"
        return
    fi
    printf '%s\n' "$rules" | /usr/bin/awk -v at="$at" '
        /^pass out / {
            count++
            key=""
            for (i=1; i<=NF; i++) {
                if ($i=="from" && $(i+2)=="port") src=$(i+1) "." ($(i+3)=="=" ? $(i+4) : $(i+3))
                if ($i=="to" && $(i+2)=="port") dst=$(i+1) "." ($(i+3)=="=" ? $(i+4) : $(i+3))
            }
            if (src ~ /\.[0-9]+$/ && dst ~ /\.[0-9]+$/) key=src " " dst
            src=dst=""
        }
        /Packets:.*Bytes:/ && key {
            for (i=1; i<NF; i++) {
                if ($i=="Packets:") packets=$(i+1)
                if ($i=="Bytes:") bytes=$(i+1)
            }
            entries[++n]=key " " packets " " bytes
            key=""
        }
        END {
            if (n != count) {print "PF-UNKNOWN", at; exit}
            print "PF-VOICE", at
            for (i=1; i<=n; i++) print "PF-RULE", entries[i]
        }'
}
START=$(/bin/date +%s)
{
    printf 'ZapretMac — диагностика Discord (максимум 120 секунд)\n'
    printf 'Эксперимент D · Динамические исключения PF для HTTPS отключены\n'
    printf 'Дата начала: '; /bin/date '+%Y-%m-%d %H:%M:%S %z'
    printf 'Стратегия: '; /usr/bin/sudo -u "#$TEST_UID" /bin/cat "$DATA_ROOT/selected-strategy" 2>/dev/null || true
    printf 'IPSet: '; /usr/bin/sudo -u "#$TEST_UID" /bin/cat "$DATA_ROOT/ipset-mode" 2>/dev/null || true
    mode=$(/usr/bin/sudo -u "#$TEST_UID" /bin/cat "$DATA_ROOT/voice-direct" 2>/dev/null || true)
    [ "$mode" = enabled ] || mode=disabled
    printf '\nПрямой голос Discord · %s\n' "$mode"
    printf '\nСнимки реальных TCP/UDP соединений Discord. bytes_in/out — счётчики ОС.\n'
    printf 'Пакеты с неизвестными портами видны здесь, если ОС публикует сокет.\n'
} >"$TMP/sockets"
while [ "$(( $(/bin/date +%s) - START ))" -lt 120 ] && [ ! -e "$CANCEL" ]; do
    {
        /bin/date '+%Y-%m-%d %H:%M:%S %z'
        /bin/sh "$BASE/status.sh" >/dev/null 2>&1
        printf 'Состояние службы: %s; PID: ' "$?"
        /bin/cat /var/run/zapret-macos.engine.pid 2>/dev/null || printf 'нет'
        printf '\n'
        voice_snapshot
        /sbin/route -n get default 2>/dev/null | /usr/bin/awk '/interface:|gateway:/{print}'
        set --
        for pid in $(/usr/bin/pgrep -u "$TEST_UID" -f '/Discord[^/]*/Contents/' 2>/dev/null); do
            set -- "$@" -p "$pid"
        done
        if [ "$#" -gt 0 ]; then
            /usr/bin/nettop -L 1 -n -x -m udp -J interface,bytes_in,bytes_out "$@" 2>&1
            /usr/bin/nettop -L 1 -n -x -m tcp -J interface,state,bytes_in,bytes_out,rtt_avg,rtt_var "$@" 2>&1
        else
            printf 'Процесс Discord не найден.\n'
        fi
        printf '\n'
    } >>"$TMP/sockets"
    sleep 2
done
finish_capture
{
    /bin/cat "$TMP/sockets"
    printf '\nСетевые UDP-заголовки (временная метка, интерфейс, направление, адреса/порты, длина).\n'
    printf 'Захват ограничен известными сетями и историческими портами Discord.\n'
    /bin/cat "$TMP/packets"
    printf '\nСтатистика захвата:\n'
    /bin/cat "$TMP/capture-errors"
    printf '\nПоследние события сетевой службы:\n'
    /usr/bin/grep -E 'run[.]sh\[|BPF reinject rejected' "$RUNTIME/engine.log" 2>/dev/null | /usr/bin/tail -100 || true
    printf '\nДата окончания: '; /bin/date '+%Y-%m-%d %H:%M:%S %z'
} | /usr/bin/sudo -u "#$TEST_UID" /usr/bin/tee "$REPORT" >/dev/null || exit 1
