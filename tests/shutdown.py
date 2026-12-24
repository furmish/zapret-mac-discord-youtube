"""Run real stop/status scripts against a private, simulated launchd and PF."""
from pathlib import Path
import os
import subprocess
import tempfile

payload = Path(__file__).resolve().parents[1] / 'macos/Payload'
with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    env = dict(os.environ, MOCK=work)
    mocks = r'''
cd "$MOCK" || exit 99
fake_launchctl() {
    case "$1" in
      print)
        [ -f loaded ] || return 1
        if [ -f exiting ] && [ ! -f blocked ]; then
            echo x >> polls
            if [ "$(wc -l < polls)" -gt 3 ]; then rm loaded; return 1; fi
        fi
        echo 'pid = 1234' ;;
      bootout) touch exiting ;;
      disable) touch disabled ;;
      *) exit 98 ;;
    esac
}
fake_pfctl() {
    case "$*" in
      *' -F '*) touch flushed; [ ! -e stale ] ;;
      *' -sr') if [ -f stale ]; then echo 'pass route-to (utun50 ...)'; fi ;;
      '-X 42') touch released ;;
      *) return 1 ;;
    esac
}
fake_pgrep() { if [ -f worker ]; then echo 12345; else return 1; fi; }
fake_kill() { echo "$*" >> signals; if [ "$1" = -KILL ]; then rm worker; fi; }
fake_sysctl() { echo "$*" > sysctl; }
'''
    for name in ['stop.sh', 'status.sh']:
        body = (payload / name).read_text()
        for directory in ['/var/run/', '/var/db/', '/Library/LaunchDaemons/']:
            body = body.replace(directory, work + '/')
        for tool in ['/bin/launchctl','/sbin/pfctl','/usr/bin/pgrep','/usr/sbin/sysctl']:
            body = body.replace(tool, 'fake_' + Path(tool).name)
        body = body.replace('/sbin/ifconfig', 'false').replace('/bin/sleep', ':')
        body = body.replace('kill -', 'fake_kill -')
        (root / name).write_text(mocks + body)

    def invoke(script='stop.sh', expected=0):
        proc = subprocess.run(['/bin/sh', root / script], env=env, timeout=8, capture_output=True)
        assert proc.returncode == expected, (script, proc.returncode, proc.stderr)

    for name in ['loaded','worker','blocked']:
        (root / name).touch()
    for suffix in ['ready','waiting','conf','engine.pid','events','voice','uploads']:
        (root / ('zapret-macos.' + suffix)).touch()
    (root / 'zapret-macos.pf-token').write_text('42')
    (root / 'zapret-macos.keepinit').write_text('75000')
    invoke(expected=1)
    assert not (root / 'flushed').exists() and not (root / 'signals').exists()
    (root / 'blocked').unlink()
    invoke()
    assert (root / 'signals').read_text().splitlines() == ['-TERM 12345', '-KILL 12345']
    assert (root / 'released').exists() and (root / 'disabled').exists()
    assert (root / 'sysctl').read_text().strip() == '-w net.inet.tcp.keepinit=75000'
    assert not list(root.glob('zapret-macos.*'))
    invoke()
    invoke('status.sh', 10)
    (root / 'stale').touch()
    invoke('status.sh', 11)
    invoke(expected=1)
    (root / 'stale').unlink()
    (root / 'worker').touch()
    invoke('status.sh', 11)
print('Stop: delayed bootout, blocked cleanup, stale PF, orphaned workers and repeated shutdown OK.')
