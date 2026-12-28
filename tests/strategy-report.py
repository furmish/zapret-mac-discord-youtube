"""Run the real ranking and report loop with local probe fixtures only."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
src = (root / 'macos/Payload/test-strategies.sh').read_text()
loop = src[src.index('voice_audit_for_strategy()'):].replace('/sbin/route', 'fake_route')
fixture = r'''
set -u
TMP=$1 SOURCE=$1 DATA_ROOT=$1 MODE=$2
REPORT=$TMP/report RANKING=$TMP/ranking
TAB=$(printf '\t')
TEST_MODE=full
if [ "$MODE" = quick ]; then TEST_MODE=quick; fi
 VOICE_AUDIT_DISABLED=0 CANCELLED=0
VOICE_AUDIT_IP=192.0.2.1 VOICE_AUDIT_PORT=50000 VOICE_AUDIT_PORTS=1024-65535
ORIGINAL_IPSET=loaded
run_user() { if [ "$1" = /usr/bin/curl ]; then [ "$MODE" != legacy ]; else "$@"; fi; }
append_report() { cat >>"$REPORT"; }
write_user_file() { cat >"$1"; }
set_progress() { :; }
fake_route() { echo 'interface: en0'; }
cancel_requested() { [ -f "$TMP/cancel" ]; }
game_filter_udp_covers_voice() { return 1; }
set_override() { :; }
discover_target() {
    { [ "$1" != 9 ] || [ "$MODE" = quick ]; } && [ "$MODE" != dns ] || return 0
    printf '2\t0\t192.0.2.%s\t000\t0\n' "$1" >"$TMP/selected-$1"
}
start_strategy() { echo "$1" >>"$TMP/starts"; }
restart_engine() {
    [ "$MODE" != quick ] && [ -s "$TMP/1-ping" ] || exit 91
}
voice_fake_sequences() { echo "B B"; }
audit_voice_once() {
    VOICE_AUDIT_KIND=ok VOICE_AUDIT_DETAIL=checked
    if [ "$MODE" = fail ] || [ "$STRATEGY_ID" = bad ]; then VOICE_AUDIT_KIND=fail; fi
    if [ "$MODE" = cancel ] && [ "$STRATEGY_ID" = second ]; then touch "$TMP/cancel"; fi
}
ping_test() {
    if [ "$INDEX" = 1 ]; then sleep 0.05; fi
    echo x >>"$TMP/pings"
    echo FAIL >"$2"
}
curl_test() {
    result=OK
    case "$STRATEGY_ID/$1/$INDEX" in
      first/tls12/1|first/tls12/2|second/tls12/3|second/tls12/4|weak/tls12/*) result=FAIL ;;
    esac
    if [ "$MODE" = quick ]; then result=OK; fi
    printf '%s\t200\t0.1\n' "$result" >"$4"
}
tls13_test() {
    result=OK
    case "$STRATEGY_ID/$INDEX" in first/1|second/3) result=FAIL ;; esac
    if [ "$MODE" = quick ]; then result=OK; fi
    printf '%s\t200\t0.1\n' "$result" >"$3"
}
'''

def check(mode):
    with tempfile.TemporaryDirectory() as work:
        d = Path(work)
        (d / 'strategies.tsv').write_text('weak\tWeak\nfirst\tFirst\nsecond\tSecond\nbad\tBad\n')
        (d / 'stop.sh').write_text('#!/bin/sh\nexit 0\n')
        (d / 'stop.sh').chmod(0o755)
        old = "fake\t0\t0\nsecond\t1\t1\n"
        (d/'ranking').write_text(old)
        subprocess.run(['/bin/sh', '-c', fixture + loop, 'test', work, mode],
                       check=True, stdout=subprocess.DEVNULL, timeout=10)
        report = (d / 'report').read_text()
        assert '\nIP:\n' not in report and '192.0.2.2' not in report
        if mode in ('quick','cancel','fail','dns'):
            assert (d/'ranking').read_text() == old
        if mode == 'dns':
            assert not (d/'starts').exists()
            return
        if mode == 'quick':
            assert (d/'starts').read_text() == 'second\n'
            assert 'Лучшая: Second (27/27)' in report
            return
        assert len((d/'pings').read_text().splitlines()) == 8
        if mode == 'cancel':
            assert 'Остановлено' in report and 'Лучшая:' not in report
        else:
            assert (d / 'starts').read_text().splitlines() == ['weak', 'first', 'second', 'bad']
        if mode in ('cancel', 'dns', 'fail'):
            assert 'Доступность доменов' not in report
            return
        assert 'Доступность доменов — First\n' in report
        assert (d / 'ranking').read_text().startswith('first\t')
        rows = [line.split() for line in report.splitlines() if line.startswith(('discord.', 'gateway.', 'www.gstatic.'))]
        assert rows[0][1:] == ['FAIL', 'FAIL', 'OK', 'FAIL', '-' if mode == 'legacy' else 'FAIL']
        assert rows[1][1] == ('FAIL' if mode == 'legacy' else 'OK')
        assert rows[2][1:3] == ['NO', 'DNS']
        assert 'Лучшая: First, Second (' + ('14/16)' if mode == 'legacy' else '21/24)') in report

for mode in ('quick', 'normal', 'legacy', 'cancel', 'dns', 'fail'):
    check(mode)
print('Strategy report: tied leaders, no extra pass, TLS fallback, DNS, voice, cancellation and restart barrier OK.')

# Exercise the same process ownership check as launchd without starting the service.
run = (root / 'macos/Payload/run.sh').read_text()
selection = run[run.index('STRATEGY=$('):run.index('if [ -L "$DATA_ROOT" ]')]
ack = run[run.index('if [ -n "$TEST_OWNER" ]'):run.index('\nfi', run.index('if [ -n "$TEST_OWNER" ]')) + 3]
override = src[src.index('set_override()'):src.index('restore()')]
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    script = work / 'test-strategies.sh'
    (work / 'selected-strategy').write_text('general')
    block = (selection + ack).replace('/var/run/zapret-macos.test', str(work/'trial'))
    block = block.replace('/Library/ZapretMac/ZapretMac.app/Contents/Resources/Payload/test-strategies.sh', str(script))
    script.write_text('set -eu\nBASE=$1 DATA_ROOT=$2 OVERRIDE=$2/trial\n' + override + '''
set_override general-alt4 overlap
''' + block + '''
test "$STRATEGY" = general-alt4
test "$TEST_OVERLAP" = 1
cmp "$OVERRIDE" "$OVERRIDE.applied"
set_override general-alt4 normal
test ! -e "$OVERRIDE.applied"
echo '1 general-alt4 overlap' >"$OVERRIDE"
''' + block + '''
test "$STRATEGY" = general
test "$TEST_OVERLAP" = 0
test ! -e "$OVERRIDE.applied"
''')
    subprocess.run(['/bin/sh', script, root/'macos/Payload', work], check=True)
    assert (work / 'selected-strategy').read_text() == 'general'
print('Temporary profile ownership, acknowledgement and stale owner recovery OK.')
