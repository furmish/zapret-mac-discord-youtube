import os
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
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
        '/usr/sbin/tcpdump': 'echo "09:00:00 (en0, in) 66.22.176.1.50000 > 192.0.2.1.12345: UDP, length 150"\necho "1 packet captured" >&2\n',
        '/sbin/route': 'printf "gateway: 192.0.2.254\\ninterface: en0\\n"\n',
        '/usr/bin/pgrep': 'echo 123\n',
        '/usr/bin/nettop': 'echo "Discord.123,en0,100,200"\n',
        'sleep 2': 'touch "$TEST_CANCEL"',
    }
    script = (ROOT / 'macos/Payload/voice-monitor.sh').read_text()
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
    report = (data / 'voice-monitor.txt').read_text()
    assert 'general-alt4' in report
    assert 'Discord.123,en0,100,200' in report
    assert 'UDP, length 150' in report
    assert '1 packet captured' in report
    assert 'run.sh[42]: ready' in report
    assert 'BPF reinject rejected 1 packet' in report
    print('Voice monitor: socket counters, UDP headers, service events and cancellation report OK')
