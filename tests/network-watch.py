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
            if line.strip() == event:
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
                expect(proc, b'uploads')
                voice.write_bytes(b'1')
                expect(proc, b'voice')
                os.utime(hints, (1, 1))
                os.utime(voice, (1, 1))
                expect(proc, b'idle')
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
