"""Use the real macOS notification helper, but no real PF or interfaces."""
import os
from pathlib import Path
import select
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
watch = root / 'build/macos/network-watch'
network = root / 'macos/Payload/network.sh'

def expect(proc, event):
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        if select.select([proc.stdout], [], [], 1)[0]:
            line = proc.stdout.readline()
            assert line, proc.poll()
            if line.startswith(b'tick '):
                kind, timestamp, tcp, udp = line.split()
                assert abs(int(timestamp) - time.time()) < 4
                if (tcp, udp) == event:
                    return
            elif line.strip() == event:
                return
    raise AssertionError(event)

with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)
    (base / 'bin').mkdir()
    (base / 'bin/network-watch').symlink_to(watch)
    hints = base / 'hints'
    voice = base / 'voice'
    hints.touch()
    voice.touch()
    with subprocess.Popen(['/bin/sleep', '10']) as engine:
        with subprocess.Popen([watch, str(os.getpid()), str(engine.pid), hints, voice],
                              stdout=subprocess.PIPE, bufsize=0) as proc:
            try:
                expect(proc, b'check')
                hints.write_bytes(b'1')
                expect(proc, (b'1', b'0'))
                voice.write_bytes(b'1')
                expect(proc, (b'1', b'1'))
                os.utime(hints, (1, 1))
                expect(proc, (b'0', b'1'))
                os.utime(voice, (1, 1))
                expect(proc, (b'0', b'0'))
                engine.terminate()
                # Exit must interrupt the watcher before its 12 s fallback.
                assert proc.wait(timeout=2) == 0
            finally:
                engine.terminate()
                proc.kill()

    # run.sh must be interruptible even while blocked in read.
    script = """
    set -eu
    . "$1"
    BASE=$2
    EVENT_FILE="$2/events"
    UPLOAD_FILE="$2/hints"
    VOICE_FILE="$2/voice"
    WATCHDOG_PID=
    trap 'stop_watch' EXIT
    trap 'exit 42' TERM
    start_watch 0
    IFS= read -r event <&5
    echo "$WATCHDOG_PID"
    while IFS= read -r event <&5; do :; done
    """
    with subprocess.Popen(['/bin/sh', '-c', script, 'test', network, base],
                          stdout=subprocess.PIPE, bufsize=0) as proc:
        try:
            assert select.select([proc.stdout], [], [], 3)[0]
            pid = int(proc.stdout.readline())
            assert not (base / 'events').exists()
            proc.terminate()
            assert proc.wait(timeout=2) == 42
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError("watcher survived supervisor cleanup")
        finally:
            proc.kill()
print('Native upload notifications, engine exit and stop while waiting passed')

# Exercise the real event dispatcher with counted socket scans.
body = (network.parent / 'run.sh').read_text()
dispatcher = body[body.index('refresh_tick()'):body.index('release_pf_token()')]
subprocess.run(['/bin/sh', '-c', 'set -eu\n' + dispatcher + '''
UPLOAD_RULES= VOICE_RULES= VOICE_PEERS= scans=
refresh_uploads() { scans="${scans}T"; test "$2" = 12; }
refresh_voice() { scans="${scans}U"; test "$2" = 12; }
refresh_tick 12 0 0
test -z "$scans"
refresh_tick 12 1 0
test -z "$scans"
refresh_tick 12 1 1
test "$scans" = U
VOICE_PEERS=pending
refresh_tick 12 0 0
test "$scans" = UU
UPLOAD_RULES=active
refresh_tick 12 0 1
test "$scans" = UUU
'''], check=True)
