import os
import socket
import struct
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'build/macos/ZapretMac.app/Contents/MacOS/ZapretMac'


def app(mode, data):
    return subprocess.check_output([APP, mode], input=data, text=True, timeout=10)


def row(at, iface='en0', incoming=False, n=180, sport=52343, dport=19315, rtp=''):
    src, dst = f'192.0.2.1.{sport}', f'104.29.147.35.{dport}'
    if incoming:
        src, dst = dst, src
    direction = 'in' if incoming else 'out'
    return f'{at} ({iface}, {direction}) IP {src} > {dst}: UDP, length {n}{rtp}\n'


def packet(at, seq, stream=12345678, pt=120):
    rtp = struct.pack('!BBHII', 0x80, pt, seq, 0, stream) + b'secret' * 28
    udp = struct.pack('!HHHH', 52343, 19315, len(rtp) + 8, 0) + rtp
    data = struct.pack('!BBHHHBBH4s4s', 69, 0, 20 + len(udp), 1, 0, 64, 17, 0,
                       socket.inet_aton('192.0.2.1'), socket.inet_aton('104.29.147.35')) + udp
    # pktap and Ethernet headers are retained by tcpdump -xx.
    data = bytes(108 + 14) + data
    return row(at) + ''.join(f'\t0x{i:04x}:  {data[i:i+16].hex(" ", 2)}\n'
                              for i in range(0, len(data), 16))


start = ('Состояние службы: 0; PID: 123  gateway: 192.0.2.254\n  interface: en0\n'
         'udp4 *:52343<->*:*,en0,100,200,\nudp4 *:52344<->*:*,en0,100,200,\n')
end = '0 packets dropped by kernel\n'
headers = app('--voice-headers', ''.join(packet(f'09:00:00.{i:06}', n) for i, n in
              enumerate([65534, 0, 65535, 0, 2, 4, 3, 5000])) +
              packet('09:00:01.000000', 100, stream=10) + packet('09:00:02.000000', 1, pt=200))
assert headers.count('RTP? 1 ') == 8 and headers.count('RTP? 2 ') == 1, headers
assert '0x' not in headers and '7365' not in headers and '12345678' not in headers
info = app('--voice-summary', start + headers + end)
assert 'пропуски номеров 1, вне порядка 2, повторы 1, скачки 1' in info, info

trace = (row('23:59:59.999000', 'utun50', n=8) + row('00:00:00.001000', n=8) +
         row('00:00:00.071000', incoming=True, n=8) + row('00:00:00.080000', n=52) +
         row('00:00:01.000000', 'utun50', n=74, sport=52344) +
         row('00:00:01.000100', n=1200, sport=52344) + row('00:00:01.000200', n=74, sport=52344) +
         row('00:00:01.040000', incoming=True, n=74, sport=52344) +
         row('00:00:01.100000', 'utun50', sport=52344, rtp=' RTP? 1 1') +
         row('00:00:01.101000', sport=52344, rtp=' RTP? 1 2') +
         row('00:00:01.110000', sport=60000, dport=50000))
info = app('--voice-summary', start + trace + end)
assert 'совпало 1/2' in info.lower() and 'сопоставлено 2 из 3' in info, info
assert 'ответы 1/1' in info and '70.00 мс' in info and '2.00 мс' in info
assert '52343 → 52344' in info and '60000' not in info
first, rest = trace.split('\n', 1)
mixed = (start + 'udp4 *:52345<->*:*,en0,1200000,200,\n' + first + '\n' +
         row('23:59:59.999100', n=8, sport=52345) +
         row('23:59:59.999200', incoming=True, n=8, sport=52345) +
         row('23:59:59.999300', n=52, sport=52345) + rest +
         row('00:00:02.000000', incoming=True, n=1100, sport=52345) * 950 + end)
info = subprocess.check_output([APP, '--voice-summary', '00:00:01.100'], input=mixed, text=True)
assert '52343 → 52344' in info and 'возможная демонстрация' in info, info
assert '00:00:01.100  ±3 с' in info and '52344 · вероятный голос · 2 / 1 / 1' in info
assert 'Нет подходящих UDP' in app('--voice-summary', start)
info = app('--voice-summary', start + row('09:00:00', n=74) +
           '80000 packets captured\n3 packets dropped by kernel\n')
assert 'Нет входящих' in info and 'предел 80 000' in info and 'пропустило при захвате 3' in info
direct = (start + 'Прямой голос Discord · enabled\nPF-VOICE 10:00:00\n'
          'PF-RULE 192.0.2.1.52343 104.29.147.35.19315 40 4000\n'
          'PF-VOICE 10:00:02\nPF-UNKNOWN 10:00:04\n' +
          row('10:00:00.010000', rtp=' RTP? 1 101') + row('10:00:00.140000', rtp=' RTP? 1 101') +
          row('10:00:00.200000', incoming=True) + end)
info = subprocess.check_output([APP, '--voice-summary', '10:00:00.100'], input=direct, text=True)
for expected in ['10:00:00  Прямое правило PF обнаружено', '10:00:02  Прямое правило PF снято',
                 '40 пак. (4000 Б)', '0 / 0 / 1 / 2', '130.00 мс', 'Часть снимков', 'включён']:
    assert expected in info, info
assert 'Нет исходящих' not in info
assert 'подтвердить не удалось' in app('--voice-summary', direct.replace('19315 40', '19316 40'))
overlap = (start + row('10:00:00', n=74) + row('10:00:00.05', n=74, incoming=True) +
           row('10:00:02', n=74, sport=52344) + row('10:00:02.084', n=8) +
           row('10:00:02.100', n=74, incoming=True, sport=52344) + row('10:00:03', sport=52344))
assert '52343 → 52344' in app('--voice-summary', overlap)
assert 'Возможная смена сервера' in app('--voice-summary', overlap.replace('52344 > 104.29.147.35.19315', '52344 > 104.29.147.35.19316').replace('19315 > 192.0.2.1.52344','19316 > 192.0.2.1.52344'))

# Exercise a complete report with fixture counters instead of starting a
# privileged packet capture or touching the user's installed service/data.
with tempfile.TemporaryDirectory(prefix='zapret-monitor-') as directory:
    temp = Path(directory)
    data = temp / 'Library/Application Support/ZapretMac'
    data.mkdir(parents=True)
    (data / 'selected-strategy').write_text('general-alt4\n')
    (data / 'ipset-mode').write_text('loaded\n')
    cancel = data / 'voice-monitor-cancel'
    base = temp / 'payload'
    base.mkdir()
    (base / 'discord-voice-ips.txt').write_text('66.22.176.0/24\n')
    (base / 'status.sh').write_text('exit 0\n')
    runtime = temp / 'runtime'
    runtime.mkdir()
    (runtime / 'engine.log').write_text('run.sh[42]: ready\nBPF reinject rejected 1 packet\n')
    pidfile = temp / 'engine.pid'
    pidfile.write_text('42\n')

    mocks = {
        '/usr/bin/sudo': 'shift 2\nexec "$@"\n',
        '/usr/sbin/tcpdump': 'echo "09:00:00 (en0, in) IP 66.22.176.1.50000 > 192.0.2.1.12345: UDP, length 150"\necho "1 packet captured" >&2\n',
        '/sbin/pfctl': 'echo "pass out quick inet proto udp from 192.0.2.1 port = 52343 to 104.29.147.35 port = 19315 no state"\necho "  [ Evaluations: 9 Packets: 8 Bytes: 420 States: 0 ]"\n',
        '/sbin/route': 'printf "gateway: 192.0.2.254\\ninterface: en0\\n"\n',
        '/usr/bin/pgrep': 'echo 123\n',
        '/usr/bin/nettop': 'echo "Discord.123,en0,100,200"\n',
        'sleep 2': 'touch "$TEST_CANCEL"',
    }
    script = (ROOT / 'macos/Payload/voice-monitor.sh').read_text()
    script = script.replace('$BASE/../../MacOS/ZapretMac', str(APP))
    for original, content in mocks.items():
        if original == 'sleep 2':
            script = script.replace(original, content)
            continue
        mock = temp / Path(original).name
        mock.write_text('#!/bin/sh\n' + content)
        mock.chmod(0o755)
        script = script.replace(original, str(mock))
    # Only the path whitelist and installed locations differ in the fixture.
    script = script.replace("/Users/*/'Library/Application Support/ZapretMac'", "*'/Library/Application Support/ZapretMac'")
    script = script.replace('/Library/Application Support/ZapretMac\'\nTMP=', str(runtime) + "'\nTMP=")
    script = script.replace('/var/run/zapret-macos.engine.pid', str(pidfile))
    test_script = temp / 'monitor.sh'
    test_script.write_text(script)
    subprocess.run(['/bin/sh', str(test_script), str(base), str(data), '501'],
                   env={**os.environ, 'TEST_CANCEL': str(cancel)}, timeout=10, check=True)
    report = (data / 'voice-monitor-D.txt').read_text()
    assert 'Эксперимент D' in report
    assert 'Прямой голос Discord · disabled' in report
    (data / 'voice-direct').write_text('enabled\n')
    cancel.unlink(missing_ok=True)
    subprocess.run(['/bin/sh', str(test_script), str(base), str(data), '501'],
                   env={**os.environ, 'TEST_CANCEL': str(cancel)}, timeout=10, check=True)
    assert 'Прямой голос Discord · enabled' in (data / 'voice-monitor-D.txt').read_text()
    assert 'PF-RULE 192.0.2.1.52343 104.29.147.35.19315 8 420' in report, report[:900]
    assert 'general-alt4' in report
    assert 'Discord.123,en0,100,200' in report
    assert 'UDP, length 150' in report
    assert '1 packet captured' in report
    assert 'run.sh[42]: ready' in report
    assert 'BPF reinject rejected 1 packet' in report
    print('Voice monitor: socket counters, UDP headers, service events and cancellation report OK')
