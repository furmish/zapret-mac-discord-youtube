import os
import socket
import struct
import subprocess
import tempfile
import time
from pathlib import Path

root = Path(__file__).resolve().parents[1]
payload = root / 'macos/Payload'
engine_path = root / 'build/macos/test-engine'

VOICE_PORT = 50000
GAME_PORT = 27015
IPDISC = b'\x00\x01\x00\x46' + b'\x00' * 70
STUN = struct.pack('!HHI', 1, 0, 0x2112a442) + bytes(range(12))
# Same RTP-like prefixes as tests/discord.py: payload type 120 (Opus).
MEDIA = bytes([0x80, 0x78]) + bytes((i * 37 + 11) & 0xff for i in range(158))
MEDIA_AFTER = bytes([0x80, 0x78]) + bytes((i * 53 + 29) & 0xff for i in range(158))
GAME_MEDIA = bytes((i * 17 + 3) & 0xff for i in range(60))

profile = subprocess.check_output([
    'sh', payload / 'render-profile.sh', payload, payload / 'default-lists',
    payload / 'ipset-none.txt', 'general-alt4', 'ws-disorder', '12', '12',
])


def ipv4_udp(data, sport, dport, dst='192.0.2.2', ident=1):
    l4 = struct.pack('!HHHH', sport, dport, 8 + len(data), 0) + data
    ip = struct.pack('!BBHHHBBH4s4s', 69, 0, 20 + len(l4), ident, 0, 64, 17, 0,
                     socket.inet_aton('192.0.2.1'), socket.inet_aton(dst))
    return struct.pack('!I', socket.AF_INET) + ip + l4


def recv_udp(link, original, timeout=2, quiet=0.04):
    frames = []
    deadline = time.monotonic() + timeout
    while (not frames or frames[-1] != original) and time.monotonic() < deadline:
        link.settimeout(max(0.01, deadline - time.monotonic()))
        try:
            frames.append(link.recv(65535)[28:])
        except socket.timeout:
            break
    if frames:
        while True:
            link.settimeout(quiet)
            try:
                frames.append(link.recv(65535)[28:])
            except socket.timeout:
                break
    return frames


def make_sender(tun, link):
    ident = [0]

    def send(data, sport, dport=VOICE_PORT, dst='192.0.2.2'):
        ident[0] += 1
        tun.send(ipv4_udp(data, sport, dport, dst=dst, ident=ident[0]))
        frames = recv_udp(link, data)
        assert frames and frames[-1] == data, (len(frames), len(frames[-1]) if frames else None)
        return frames

    return send


def run_engine(scenario, hints, voice=True, config_bytes=profile):
    tun, child = socket.socketpair(type=socket.SOCK_DGRAM)
    link, wire = socket.socketpair(type=socket.SOCK_DGRAM)
    # A complete burst can exceed Darwin's default AF_UNIX datagram buffer
    # before the Python reader is scheduled. Match the strategy test harness.
    link.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 262144)
    wire.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 262144)
    link.settimeout(4)
    with tempfile.NamedTemporaryFile() as config, tempfile.TemporaryFile() as log:
        config.write(config_bytes)
        config.flush()
        env = {**os.environ, 'TEST_TUN': str(child.fileno()), 'TEST_LINK': str(wire.fileno()),
               'ZAPRET_IFACE': 'en0'}
        if voice:
            env['ZAPRET_VOICE_FD'] = str(hints.fileno())
        proc = subprocess.Popen([engine_path, '@' + config.name], stdout=log, stderr=log,
                                pass_fds=(child.fileno(), wire.fileno(), hints.fileno()), env=env)
        try:
            scenario(tun, link, hints)
        except Exception:
            log.seek(0)
            print(log.read().decode(errors='replace')[-2000:])
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            for sock in (tun, child, link, wire):
                sock.close()


def records(hints):
    size = os.fstat(hints.fileno()).st_size
    data = os.pread(hints.fileno(), size, 0)
    return [data[i:i + 128].decode() for i in range(0, len(data), 128)]


def test_hints():
    with tempfile.NamedTemporaryFile() as hints:
        def scenario(tun, link, h):
            size = lambda: os.fstat(h.fileno()).st_size
            send = make_sender(tun, link)

            # IP Discovery establishes the voice flow, media itself reports it.
            send(IPDISC, 50020)
            assert size() == 0
            send(MEDIA, 50020)
            assert size() == 128
            first = records(h)[0]
            assert len(first) == 128 and first.endswith('\n'), repr(first)
            fields = first.split()
            assert fields[1] == '192.0.2.1.50020' and fields[2] == '192.0.2.2.50000', fields
            assert fields[3] == '1'
            assert abs(int(fields[0]) - time.time()) <= 5, fields

            # STUN is a handshake too, and a second flow appends a record.
            send(STUN, 50021)
            assert size() == 128
            send(MEDIA_AFTER, 50021)
            assert size() == 256
            assert records(h)[1].split()[1] == '192.0.2.1.50021'

            # Media that arrives before any handshake is not reported; STUN on
            # the same flow discovers the profile, then media is reported.
            send(MEDIA, 50022)
            assert size() == 256
            send(STUN, 50022)
            assert size() == 256
            send(MEDIA_AFTER, 50022)
            assert size() == 384
            assert records(h)[2].split()[1] == '192.0.2.1.50022'

            # A 12-byte RTP header without payload is not media, and other
            # profiles (Game Filter port, unknown protocol) are not reported.
            send(MEDIA[:12], 50023)
            assert size() == 384
            send(STUN, 50023)
            send(MEDIA[:12], 50023)
            assert size() == 384
            send(MEDIA, 50023)
            assert size() == 512
            send(MEDIA, 50024, GAME_PORT)
            assert size() == 512
            send(MEDIA, 50025, GAME_PORT)
            assert size() == 512
        run_engine(scenario, hints)


def test_retry_and_disabled():
    with tempfile.NamedTemporaryFile() as hints:
        def retry(tun, link, h):
            size = lambda: os.fstat(h.fileno()).st_size
            send = make_sender(tun, link)
            send(IPDISC, 50030)
            send(MEDIA, 50030)
            assert size() == 128
            # Expire the first hint, then show that the per-flow gate holds.
            os.pwrite(h.fileno(), b'0'.ljust(127) + b'\n', 0)
            send(MEDIA_AFTER, 50030)
            assert size() == 128
            time.sleep(2.1)
            send(MEDIA, 50030)
            assert size() == 256
            assert os.pread(h.fileno(), 128, 128).decode().split()[1] == '192.0.2.1.50030'
        run_engine(retry, hints)
    with tempfile.NamedTemporaryFile() as hints:
        def disabled(tun, link, h):
            send = make_sender(tun, link)
            send(IPDISC, 50040)
            send(MEDIA, 50040)
            assert os.fstat(h.fileno()).st_size == 0
        run_engine(disabled, hints, voice=False)


def hints(*items, age=0, serial=1):
    epoch = int(time.time()) - age
    return ''.join(f'{epoch} {src} {dst} {i}\n' for i, (src, dst) in enumerate(items, serial))


def rows(*ports, proto='udp4', local='*', peer='*.*', pid=42, gen=12):
    return ''.join(f'{proto} 0 0 {local}.{port} {peer} 50 80 786896 9216 '
                   f'Discord Helper (:{pid} 00100 00000000 {gen:016x} 00000000 00000800 1 0 000000\n'
                   for port in ports)


def tick(hint_text, connections, previous='', seconds=0, samples=''):
    with tempfile.NamedTemporaryFile('w') as hints_file:
        hints_file.write(hint_text)
        hints_file.flush()
        snapshot = subprocess.check_output([
            '/usr/bin/awk', '-v', f'now={int(time.time()) + seconds}',
            '-f', payload / 'voice-rules.awk', hints_file.name, '-',
        ], input='discord 42\n' + previous + '\n' + samples + connections, text=True)
        return tuple(snapshot.split('\n--\n', 1)[i].strip() for i in range(2))


def samples(state, rx=1, tx=1, handshake=0):
    return ''.join('sample ' + ' '.join(line.split()[1:4]) + f' {rx} {tx} {handshake}\n'
                   for line in state.splitlines() if line.startswith('flow '))


def step(hint_text, connections, previous='', seconds=0):
    state, _ = tick(hint_text, connections, previous, seconds)
    return tick(hint_text, connections, state, seconds, samples(state))


def rules(*args, **kwargs):
    return step(*args, **kwargs)[1]


RULE4 = 'pass out quick inet proto udp from 192.168.0.16 port 54218 to 104.29.136.206 port 19312 no state'
RULE6 = ('pass out quick inet6 proto udp from 2001:db8::1 port 55555 '
         'to 2001:db8::2 port 50000 no state')


def test_rules():
    v4 = hints(('192.168.0.16.54218', '104.29.136.206.19312'))
    pending, value = tick(v4, rows(54218))
    assert not value
    for evidence in ['', samples(pending, rx=0), samples(pending).replace('19312', '19313'),
                     samples(pending).replace('42:', '99:'), 'voice-unavailable\n']:
        assert not tick(v4, rows(54218), pending, 2, evidence)[1]
    assert tick(v4, rows(54218), pending, 3, samples(pending))[1] == RULE4
    assert rules(v4, rows(54218)) == RULE4
    # The tuple must be fresh and the local port must still be in use.
    assert rules(v4, rows(54218), seconds=20) == ''
    assert rules(v4, rows(54218, 54219), seconds=20) == ''
    assert rules(v4, rows(54219)) == ''
    assert rules(v4, '') == ''
    assert rules(v4, rows(54218, local='192.168.0.16')) == RULE4
    assert rules(v4, rows(54218).replace('udp4', 'tcp4')) == ''
    assert rules(v4[0:0], rows(54218)) == ''
    assert rules(v4, rows(54218), seconds=-30) == ''
    state, _ = step(v4, rows(54218))
    assert rules(v4, rows(54218), state, seconds=20) == RULE4
    assert rules(v4, rows(54219), state, seconds=20) == ''
    for wrong in [rows(54218, pid=43), rows(54218, gen=13), rows(54218, proto='udp6'),
                  rows(54218, local='127.0.0.1'), rows(54218, peer='192.0.2.2.53'),
                  rows(54218) + rows(54218, pid=43)]:
        assert not rules(v4, wrong, state)
    assert not rules(v4, rows(54218, pid=43))
    assert rules(v4, rows(54218, peer='104.29.136.206.19312')) == RULE4
    closed, value = step(v4, '', state)
    assert not value and not rules(v4, rows(54218), closed)
    # Ring wraps and two destinations in one second must select the newest.
    moved = hints(('192.168.0.16.54218', '104.29.136.206.19313'), serial=65)
    for record in [moved, v4 + moved, moved + v4]:
        next_state, value = step(record, rows(54218), state)
        assert value == RULE4.replace('19312', '19313')
        assert rules(record, rows(54218), next_state, seconds=60) == value
    other = hints(('192.168.0.16.54300', '104.29.136.206.19312'), serial=2)
    newrule = RULE4.replace('54218', '54300')
    assert set(rules(other, rows(54218, 54300), state).splitlines()) == {newrule, RULE4}
    # Unrelated or malformed previous rules never survive.
    junk = 'pass out quick inet proto tcp from 192.0.2.1 port 50000 to 192.0.2.2 port 443 flags A/SA no state'
    assert rules(other, rows(54218, 54300), junk) == newrule
    assert rules(v4, rows(54218), 'pass out quick inet proto udp from 192.168.0.16 port 54218 to 104.29.136.206 port 19312 flags S/SA no state', seconds=20) == ''
    # Malformed hints are ignored.
    assert rules('garbage 192.168.0.16.54218 104.29.136.206.19312\n', rows(54218)) == ''
    assert rules(hints(('192.168.0.16.54218', '104.29.136.206.99999')), rows(54218)) == ''
    assert rules(hints(('192.168.0.16.54218', '104.29.136.206.0')), rows(54218)) == ''
    assert rules(hints(('not-an-ip.54218', '104.29.136.206.19312')), rows(54218)) == ''
    assert rules(hints(('192.168.0.16.54218', '2001:db8::2.50000')), rows(54218)) == ''
    assert rules(hints(('2001:db8::1.55555', '2001:db8::2.50000')), rows(55555)) == ''
    assert rules(hints(('2001:db8::1.55555', '2001:db8::2.50000')), rows(55555, proto='udp6')) == RULE6
    assert rules(hints(('2001:db8::1.55555', '2001:db8::2.50000')), rows(55555, proto='udp46')) == RULE6
    # The cap and deterministic order for a large number of live flows.
    many = hints(*[(f'192.168.0.16.{50000 + i}', f'104.29.136.206.{19300 + i}') for i in range(70)])
    result = rules(many, rows(*range(50000, 50070)))
    assert len(result.splitlines()) == 64, len(result.splitlines())
    for line in result.splitlines():
        subprocess.run(['/sbin/pfctl', '-n', '-q', '-a', 'com.apple/zapret-macos/voice', '-f', '-'],
                       input=line + '\n', text=True, check=True)
    for line in (RULE4, RULE6):
        subprocess.run(['/sbin/pfctl', '-n', '-q', '-a', 'com.apple/zapret-macos/voice', '-f', '-'],
                       input=line + '\n', text=True, check=True)
    print('Direct voice rules: IPv4/IPv6, expiry, replacement, malformed hints and cap OK.')


def test_recovery():
    pair = ('192.168.0.16.54218', '104.29.136.206.19312')
    live = rows(54218)
    original, _ = step(hints(pair), live)
    def advance(state, t, evidence='', hint=''):
        return tick(hint, live, state, seconds=t, samples=evidence)
    # Silence and intermittent answers must not trip the one-way timer.
    state = original
    for t in (10, 90, 150):
        state, value = advance(state, t, samples(state, rx=0))
        assert value == RULE4
    for t in (155, 160, 165, 170, 175):
        state, value = advance(state, t, samples(state, rx=int(t == 165)))
        assert value == RULE4
    # Renewed handshakes and observer failure also revoke a direct rule.
    for evidence in [samples(original, handshake=1), 'voice-unavailable\n']:
        state, value = advance(original, 1, evidence)
        assert not value and 'cooldown' in state
    state = original
    for t in (1, 6, 11, 16):
        state, value = advance(state, t, samples(state, rx=0))
        assert bool(value) == (t < 16)
    assert 'cooldown' in state
    for t in (20, 35, 40):
        state, value = advance(state, t, samples(state), hints(pair, age=-t, serial=t))
        assert not value
    state, value = advance(state, 48, samples(state), hints(pair, age=-48, serial=48))
    assert not value and 'pending' in state
    assert advance(state, 49, samples(state))[1] == RULE4
    print('Voice recovery: silence, activity, outage, new handshake, cooldown and reconfirmation OK.')


def test_all_strategies():
    # Use the exact padded engine records, including a same-port migration.
    # All traffic stays on local socketpairs. The test only renders PF text.
    def exchange(tun, link, h):
        send = make_sender(tun, link)
        previous = ''
        for serial, (port, addr) in enumerate([(19311, '104.29.136.196'),
                                                (56000, '104.29.136.206')], 1):
            send(IPDISC, 60993, port, addr)
            send(MEDIA, 60993, port, addr)
            records_now = records(h)
            assert len(records_now) == serial and int(records_now[-1].split()[3]) == serial
            ring = ''.join(records_now)
            # Even a delayed reply from the previous peer must not activate it.
            pending, value = tick(ring, rows(60993), previous, samples=samples(previous))
            assert not value
            previous, value = tick(ring, rows(60993), pending, samples=samples(pending))
            assert value == (f'pass out quick inet proto udp from 192.0.2.1 port 60993 '
                             f'to {addr} port {port} no state'), value
        assert not tick(ring, '', previous, samples=samples(previous))[1]

    strategies = sorted((payload / 'strategies').glob('*.conf.in'))
    assert strategies
    for path in strategies:
        config = subprocess.check_output([
            'sh', payload / 'render-profile.sh', payload, payload / 'default-lists',
            payload / 'default-lists/ipset-all.txt', path.name[:-8], 'ws-disorder', '12', '12',
        ])
        with tempfile.NamedTemporaryFile() as hints_file:
            run_engine(exchange, hints_file, config_bytes=config)
    print(f'{len(strategies)} strategies: engine hints, confirmation, migration to alternate port and closure OK.')


def test_native_socket():
    # Exercise the host netstat layout without sending traffic or changing PF.
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
        snapshot = subprocess.check_output(['/usr/sbin/netstat', '-anlv', '-p', 'udp'], text=True)
        local = f'127.0.0.1.{port}'
        rows_here = ''.join(line + '\n' for line in snapshot.splitlines()
                            if line.startswith('udp4') and line.split()[3] == local)
        assert rows_here
        pair = (local, '192.0.2.2.50000')
        assert not rules(hints(pair), rows_here)
        owned = f'discord {os.getpid()}\n' + rows_here
        assert rules(hints(pair), owned)
        assert not rules(hints((f'192.0.2.1.{port}', pair[1])), owned)


def test_supervisor():
    # A non-zero exit can follow a partial socket listing. It must not flush PF.
    body = (payload / 'run.sh').read_text()
    refresh = body[body.index('refresh_voice()'):body.index('release_pf_token()')]
    refresh = refresh.replace('/usr/bin/pgrep', 'lookup').replace('/usr/sbin/netstat', 'snapshot').replace('/sbin/pfctl', 'pf_mock')
    script = '''
set -eu
VOICE_FILE="$1/hints"
BASE="$2"
ANCHOR=testing
VOICE_DIRECT=enabled
VOICE_RULES=old
VOICE_STATE=
VOICE_PEERS=
VOICE_SAMPLES=
lookup() { echo 42; }
snapshot() { return "$rc"; }
pf_mock() { cat >/dev/null; }
log_warning() { :; }
''' + refresh + '''
rc=1
refresh_voice
test "$VOICE_RULES" = old
rc=0
refresh_voice
test -z "$VOICE_RULES"
# Disabled mode never touches PF even with a fresh hint.
VOICE_DIRECT=disabled
VOICE_RULES=old
rc=1
refresh_voice
test "$VOICE_RULES" = old
VOICE_DIRECT=enabled
# Simulate a child-only flush while a live voice flow still has a socket.
VOICE_RULES='pass out quick inet proto udp from 192.0.2.1 port 50000 to 192.0.2.2 port 50000 no state'
VOICE_STATE="cursor 1
flow 192.0.2.1.50000 192.0.2.2.50000 42:0000000000000001 direct $(date +%s) 0 0"
snapshot() { echo 'udp4 0 0 *.50000 *.* 0 0 1000 1000 Discord:42 00100 00000000 0000000000000001'; }
pf_mock() {
    case "$*" in
        *-sr) echo "$installed_rules" ;;
        *-v*) : ;;
        *) cat > "$written" ;;
    esac
}
written="$1/rules"
installed_rules=pass
check_voice_anchor
test ! -e "$written"
installed_rules=
check_voice_anchor
test -n "$VOICE_RULES"
test "$(cat "$written")" = "$VOICE_RULES"
test -s "$VOICE_FILE.peers"
# Failed replacement must not orphan the observer or consume the transition.
prior=$VOICE_STATE
VOICE_SAMPLES=voice-unavailable
pf_mock() { return 1; }
refresh_voice
test "$VOICE_STATE" = "$prior" && test -n "$VOICE_RULES"
pf_mock() { cat >/dev/null; }
refresh_voice </dev/null
test -z "$VOICE_RULES"
case "$VOICE_STATE" in *cooldown*) ;; *) exit 1 ;; esac
'''
    with tempfile.TemporaryDirectory() as tmp:
        # The hint must be fresh for the restore path.
        Path(tmp, 'hints').write_text(f'{int(time.time())} 192.0.2.1.50000 192.0.2.2.50000 1\n')
        subprocess.run(['/bin/sh', '-c', script, 'test', tmp, payload], check=True, timeout=10)


if __name__ == '__main__':
    test_hints()
    test_retry_and_disabled()
    test_rules()
    test_recovery()
    test_all_strategies()
    test_native_socket()
    test_supervisor()
    print('Direct voice media: hints, retries, mode switch, rules and supervisor OK.')
