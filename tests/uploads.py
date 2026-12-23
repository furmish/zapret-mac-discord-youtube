import os
import socket
import struct
import subprocess
import tempfile
import time
from pathlib import Path

from clienthello import client_hello

root = Path(__file__).resolve().parents[1]
payload = root / 'macos/Payload'
profile = subprocess.check_output([
    'sh', payload / 'render-profile.sh', payload, payload / 'default-lists',
    payload / 'ipset-none.txt', 'general-alt4', 'ws-disorder', '12', '12',
])


def rules(hints, connections, previous='', seconds=0):
    return subprocess.check_output([
        '/usr/bin/awk', '-v', f'now={int(time.time()) + seconds}',
        '-f', payload / 'upload-rules.awk',
        hints.name, '-',
    ], input=previous + '\n' + connections, text=True).strip()


def stream(engine, family, host, port, hints, retry=False):
    src, dst = ('192.0.2.1', '192.0.2.2') if family == socket.AF_INET else ('2001:db8::1', '2001:db8::2')
    addresses = socket.inet_pton(family, src) + socket.inet_pton(family, dst)
    tun, child = socket.socketpair(type=socket.SOCK_DGRAM)
    link, wire = socket.socketpair(type=socket.SOCK_DGRAM)
    link.settimeout(4)
    with tun, child, link, wire, tempfile.NamedTemporaryFile() as config, tempfile.TemporaryFile() as log:
        config.write(profile)
        config.flush()
        proc = subprocess.Popen([engine, '@' + config.name], stdout=log, stderr=log,
            pass_fds=(child.fileno(), wire.fileno(), hints.fileno()),
            env={**os.environ, 'TEST_TUN': str(child.fileno()), 'TEST_LINK': str(wire.fileno()),
                 'ZAPRET_IFACE': 'en0', 'ZAPRET_UPLOAD_FD': str(hints.fileno())})
        try:
            seq = 1000

            def send(data, flags=0x18):
                nonlocal seq
                tcp = struct.pack('!HHIIBBHHH', 55555, port, seq, 1, 80, flags, 65535, 0, 0) + data
                if family == socket.AF_INET:
                    ip = struct.pack('!BBHHHBBH', 69, 0, 20 + len(tcp), 1, 0, 64, 6, 0) + addresses
                else:
                    ip = struct.pack('!IHBB', 6 << 28, len(tcp), 6, 64) + addresses
                tun.send(struct.pack('!I', family) + ip + tcp)
                seq += len(data) + int(flags == 2)

            send(b'', 2)
            link.recv(65535)
            hello = client_hello(host) if host else b'not a TLS handshake'
            if family == socket.AF_INET6:
                # Large browser ClientHellos may span multiple TCP segments.
                send(hello[:31])
                send(hello[31:])
            else:
                send(hello)
            # The named strategy can emit multiple packets for one handshake.
            link.settimeout(0.1)
            try:
                while link.recv(65535):
                    pass
            except socket.timeout:
                pass
            link.settimeout(4)
            assert os.fstat(hints.fileno()).st_size == 0
            data = b'\x17\x03\x03\x05\x73' + b'x' * 1395
            for index in range(32):
                send(data)
                packet = link.recv(65535)
                assert packet.endswith(data)
                if index == 9:
                    assert os.fstat(hints.fileno()).st_size == 0
            if retry:
                # The connection outlives its hint, then a snapshot drops it.
                assert os.fstat(hints.fileno()).st_size == 128
                os.pwrite(hints.fileno(), b'0'.ljust(127) + bytes([10]), 0)
                send(data)
                assert link.recv(65535).endswith(data)
                assert os.fstat(hints.fileno()).st_size == 128
                time.sleep(2.1)
                send(data)
                assert link.recv(65535).endswith(data)
        except Exception:
            log.seek(0)
            print(log.read().decode(errors='replace')[-1000:])
            raise
        finally:
            proc.terminate()
            proc.wait(timeout=5)
    return src, dst


def verify(engine):
    for family, proto in ((socket.AF_INET, 'tcp4'), (socket.AF_INET6, 'tcp6')):
        with tempfile.NamedTemporaryFile() as hints:
            src, dst = stream(engine, family, 'upload.example', 443, hints, retry=True)
            assert os.fstat(hints.fileno()).st_size == 256
            row = f'{proto} 0 0 {src}.55555 {dst}.443 ESTABLISHED 5000 40000\n'
            result = rules(hints, row)
            assert f'from {src} port 55555 to {dst} port 443 flags A/SA no state' in result, result
            assert rules(hints, row, seconds=20) == ''
            assert rules(hints, row, result, seconds=20) == result
            assert rules(hints, row.replace('55555', '55556'), result) == ''
            assert rules(hints, row.replace('.443 ', '.8443 '), result) == ''
            assert rules(hints, row.replace('ESTABLISHED', 'FIN_WAIT_1'), result) == ''
            assert rules(hints, row.replace('40000', '500'), result) == ''
            assert rules(hints, '', result) == ''
            assert rules(hints, row.replace('tcp', 'udp')) == ''
            subprocess.run(['/sbin/pfctl', '-n', '-q', '-a', 'com.apple/zapret-macos/uploads', '-f', '-'],
                           input=result + '\n', text=True, check=True)
    for host, port in [('test.googlevideo.com', 443), ('upload.example', 8443), (None, 443)]:
        with tempfile.NamedTemporaryFile() as hints:
            stream(engine, socket.AF_INET, host, port, hints)
            assert os.fstat(hints.fileno()).st_size == 0
    print('HTTPS uploads: IPv4/IPv6 rules, expiry, socket isolation and YouTube WS exclusion OK.')


if __name__ == '__main__':
    verify(root / 'build/macos/test-engine')

# A non-zero exit can follow a partial socket listing. It must not flush PF.
with tempfile.TemporaryDirectory() as tmp:
    body = (payload / 'run.sh').read_text()
    refresh = body[body.index('refresh_uploads()'):body.index('release_pf_token()')]
    refresh = refresh.replace('/usr/sbin/netstat', 'snapshot').replace('/sbin/pfctl', 'pf_mock')
    script = '''
set -eu
UPLOAD_FILE="$1/hints"
BASE="$2"
ANCHOR=testing
echo "1 unused unused" > "$UPLOAD_FILE"
UPLOAD_RULES=old
snapshot() { return "$rc"; }
pf_mock() { cat >/dev/null; }
log_warning() { :; }
''' + refresh + '''
rc=1
refresh_uploads
test "$UPLOAD_RULES" = old
rc=0
refresh_uploads
test -z "$UPLOAD_RULES"
# Simulate a child-only flush while a long-lived socket remains established.
UPLOAD_RULES='pass out quick inet proto tcp from 192.0.2.1 port 50000 to 192.0.2.2 port 443 flags A/SA no state'
snapshot() { echo 'tcp4 0 0 192.0.2.1.50000 192.0.2.2.443 ESTABLISHED 0 40000'; }
pf_mock() {
    case "$*" in
        *-sr) echo "$installed_rules" ;;
        *-v*) : ;;
        *) cat > "$written" ;;
    esac
}
written="$1/rules"
installed_rules=pass
check_upload_anchor
test ! -e "$written"
installed_rules=
check_upload_anchor
test "$(cat "$written")" = "$UPLOAD_RULES"
'''
    subprocess.run(['/bin/sh', '-c', script, 'test', tmp, payload], check=True, timeout=5)
