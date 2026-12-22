"""Use new flows to exercise actual profile lookup, not just the first load."""
import os
import signal
import socket
import struct
import subprocess
import tempfile
import time
from pathlib import Path

engine = Path(__file__).resolve().parents[1] / 'build/macos/test-engine'
with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as log:
    ips, hosts = Path(tmp) / 'ips', Path(tmp) / 'hosts'
    ips.write_text('192.0.2.0/24\n')
    hosts.write_text('example.org\n')
    tun, child = socket.socketpair(type=socket.SOCK_DGRAM)
    link, wire = socket.socketpair(type=socket.SOCK_DGRAM)
    link.settimeout(4)
    with tun, child, link, wire:
        proc = subprocess.Popen([engine, '--filter-udp=443', '--hostlist=' + str(hosts),
                                 '--new', '--filter-udp=443', '--ipset=' + str(ips)],
            stdout=log, stderr=log, pass_fds=(child.fileno(), wire.fileno()),
            env={**os.environ, 'TEST_TUN': str(child.fileno()), 'TEST_LINK': str(wire.fileno()),
                 'ZAPRET_IFACE': 'en0'})

        def send(i):
            udp = struct.pack('!HHHH', 40000+i, 443, 12, 0) + b'data'
            ip = struct.pack('!BBHHHBBHII', 69, 0, 32, i, 0, 64, 17, 0, 0xc0000201, 0xc0000202)
            tun.send(struct.pack('!I', socket.AF_INET) + ip + udp)
            assert link.recv(2048).endswith(b'data')

        def loaded():
            return [s for s in os.pread(log.fileno(), 65536, 0).decode().splitlines() if s.startswith('Loaded ')]

        try:
            send(1)
            assert len(loaded()) == 2, loaded()
            ips.write_text('192.0.2.0/24\n198.51.100.0/24\n')
            hosts.write_text('example.org\nexample.net\n')
            send(2)
            assert len(loaded()) == 2
            proc.send_signal(signal.SIGHUP)
            time.sleep(.05)
            send(3)
            assert sum(s.startswith('Loaded 2 ') for s in loaded()) == 2, loaded()
            ips.unlink()
            hosts.write_bytes(bytes.fromhex('1f8b0800000000000003') + b'broken')
            time.sleep(1.1)
            send(4)
            assert proc.poll() is None
            ips.write_text('203.0.113.1\n')
            hosts.write_text('example.test\n')
            time.sleep(1.1)
            send(5)
            assert len(loaded()) == 6 and all(s.startswith('Loaded 1 ') for s in loaded()[-2:]), loaded()
        finally:
            proc.terminate()
            proc.wait(timeout=4)
print('Hostlist/IPSet cache, forced reload and recovery after missing or broken lists OK.')
