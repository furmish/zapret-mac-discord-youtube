import subprocess, tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]

def verify_supervisor():
    app = root / 'build/macos/ZapretMac.app/Contents/Resources/Payload'
    body = (app / 'run.sh').read_text()
    assert 'refresh_uploads' not in body and 'check_upload_anchor' not in body
    assert all('-F rules' in line for line in body.splitlines() if '$ANCHOR/uploads' in line)
    launch = body[body.index('unset ZAPRET_UPLOAD_FD'):body.index('ENGINE_PID=$!')]
    pf = body[body.index('PF_TCP='):body.index('# A VPN can connect')]
    # Stub external actions, capture generated rules and parse with -n only.
    pf = pf.replace('/sbin/ifconfig', ':').replace('/sbin/pfctl', 'capture_rules')
    pf = pf.replace('/bin/sh "$BASE/status.sh" --pf-only', 'true')
    assert '/sbin/' not in pf
    with tempfile.TemporaryDirectory() as temp:
        base = Path(temp)
        (base / 'bin').mkdir()
        fake = base / 'bin/utunws'
        fake.write_text("""#!/bin/sh
set -eu
test -z "${ZAPRET_UPLOAD_FD:-}"
if [ "${ZAPRET_VOICE_FD:-}" = 4 ]; then echo voice >&4; fi
""")
        fake.chmod(0o755)
        for voice in ('disabled', 'enabled'):
            subprocess.run(['sh', '-ec', '''
BASE="$1" VOICE_DIRECT="$2" IPSET_MODE=loaded STRATEGY=general-alt11
VOICE_FILE="$BASE/voice" UPLOAD_FILE="$BASE/uploads"
log_warning() { :; }
export ZAPRET_UPLOAD_FD=3
''' + launch + 'wait "$!"', 'launch', base, voice], check=True)
            assert not (base / 'uploads').exists()
            assert (base / 'voice').exists() == (voice == 'enabled')
            if voice == 'enabled':
                assert (base / 'voice').read_text().strip() == 'voice'
            for gateway in ('', 'aa:bb:cc:dd:ee:ff'):
                rules = subprocess.check_output(['sh', '-euc', '''
BASE="$1" VOICE_DIRECT="$2" GATEWAY6_MAC="$3" READY_FILE="$4"
PHYSICAL_IFACE=en0 PHYSICAL_MTU=1500 GAME_TCP=12 GAME_UDP=12
ANCHOR=testing ENGINE_PID=$$
capture_rules() { cat; }
''' + pf + 'install_intercept', 'render', app, voice, gateway, base / 'ready'])
                assert b'uploads' not in rules
                assert (b'anchor "voice"' in rules) == (voice == 'enabled')
                assert b'inet proto tcp from any to any port {80,443,' in rules
                assert b'port 1024:65535' in rules
                assert (b'inet6 proto udp' in rules) == bool(gateway)
                subprocess.run(['/sbin/pfctl', '-n', '-q', '-a', 'com.apple/zapret-macos',
                                '-f', '-'], input=rules, check=True)
    print('No HTTPS upload descriptor or PF bypass, voice and IPv4/IPv6 rules OK.')


if __name__ == '__main__':
    verify_supervisor()
