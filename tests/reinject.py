import errno
import os
import socket
import struct
import subprocess
import tempfile
from pathlib import Path


root = Path(__file__).resolve().parents[1]
engine = root / 'build/macos/test-engine'


def udp_packet(payload):
    udp = struct.pack('!HHHH', 40000, 50000, 8 + len(payload), 0) + payload
    ip = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 20 + len(udp), 1, 0,
                     64, socket.IPPROTO_UDP, 0, socket.inet_aton('192.0.2.1'),
                     socket.inet_aton('192.0.2.2'))
    return struct.pack('!I', socket.AF_INET) + ip + udp


def rejection(error, fatal=False):
    tun, child = socket.socketpair(type=socket.SOCK_DGRAM)
    link, wire = socket.socketpair(type=socket.SOCK_DGRAM)
    with tun, child, link, wire, tempfile.TemporaryFile() as log:
        proc = subprocess.Popen([engine, '--filter-udp=50000'], stdout=log,
                                stderr=log, pass_fds=(child.fileno(), wire.fileno()),
                                env={**os.environ, 'TEST_TUN': str(child.fileno()),
                                     'TEST_LINK': str(wire.fileno()), 'ZAPRET_IFACE': 'en0',
                                     'TEST_REJECT_FIRST': str(error)})
        try:
            tun.send(udp_packet(b'first'))
            if fatal:
                assert proc.wait(timeout=3) != 0, 'Invalid BPF descriptor must restart the engine'
            else:
                tun.send(udp_packet(b'second'))
                link.settimeout(3)
                assert link.recv(65535)[28:] == b'second'
                log.seek(0)
                assert b'bpf_errors=1 enobufs=' + (b'1' if error == errno.ENOBUFS else b'0') in log.read()
                assert proc.poll() is None, 'A packet rejection stopped the engine'
        except Exception:
            log.seek(0)
            print(log.read().decode(errors='replace'))
            raise
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=3)


for error in (errno.ENOBUFS, errno.EMSGSIZE, errno.EINVAL, errno.ENETDOWN):
    rejection(error)
for error in (errno.EBADF, errno.ENXIO, errno.ENODEV):
    rejection(error, fatal=True)
print('Packet rejection recovery checks OK.')
