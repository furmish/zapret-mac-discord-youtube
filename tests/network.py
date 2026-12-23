"""Exercise supervisor transitions without changing routes, PF or launchd."""
from pathlib import Path
import subprocess
import tempfile

payload = Path(__file__).resolve().parents[1] / "macos/Payload"
network = (payload / "network.sh").read_text()
for command in ("/sbin/route", "/sbin/ifconfig", "/usr/sbin/arp", "/sbin/ping"):
    network = network.replace(command, "mock_" + Path(command).name)

mocks = """
iface=utun8
gateway=10.0.0.1
ip=10.0.0.5
mtu=1500
mac=12:34:56:78:90:ab
active=active
occupied=no
mock_route() { printf 'interface: %s\\ngateway: %s\\n' "$iface" "$gateway"; }
mock_ifconfig() {
    if [ "$1" = utun50 ]; then [ "$occupied" = yes ]; return; fi
    echo "$1: flags=123<UP> mtu $mtu"
    echo "ether 02:00:00:00:00:01"
    echo "inet $ip netmask 0xffffff00"
    echo "status: $active"
}
mock_arp() { echo "? ($gateway) at $mac on en0 ifscope"; }
mock_ping() { return 1; }
log_warning() { echo "$*"; }
"""

def run(script, *args, expected=0):
    p = subprocess.run(["/bin/sh", "-c", script, "test", *args],
                       capture_output=True, text=True, timeout=6)
    assert p.returncode == expected, (p.returncode, p.stdout, p.stderr)
    return p.stdout

with tempfile.TemporaryDirectory() as temp:
    waiting = Path(temp) / "zapret-macos.waiting"
    output = run("set -eu\n" + network + mocks + """
WAIT_FILE=$1
step=0
sleep() {
    read -r owner reason < "$WAIT_FILE"
    [ "$owner" = "$$" ] || exit 2
    step=$((step+1))
    case $step in
        1) [ "$reason" = vpn ] || exit 3 ;;
        2) iface= ;;
        3) [ "$reason" = network ] || exit 4; iface=en0; active=inactive ;;
        4) active=active; mac='(incomplete)' ;;
        5) mac=12:34:56:78:90:ab; occupied=yes ;;
        6) [ "$reason" = vpn ] || exit 5; occupied=no ;;
        *) exit 6 ;;
    esac
}
wait_for_network
[ "$step" = 6 ] && [ "$SOURCE_IP" = "$ip" ] && [ "$PHYSICAL_MTU" = 1500 ] &&
    [ "$GATEWAY_MAC" = "$mac" ] && [ ! -e "$WAIT_FILE" ]
""", str(waiting))
    assert output.count("paused") == 3 and output.count("available") == 1, output

    status = (payload / "status.sh").read_text().replace("/var/run/", temp + "/")
    status = status.replace("/bin/launchctl", "mock_job").replace("/usr/bin/pgrep", "false")
    status = 'mock_job() { echo "    pid = 1234"; }\n' + status
    for marker, code in (("1234 network", 12), ("1234 vpn", 13),
                         ("1233 vpn", 11), ("1234 invalid", 11)):
        waiting.write_text(marker + "\n")
        run(status, expected=code)
    run(status.replace('echo "    pid = 1234"', "return 1"), expected=10)
print("network wait, resume and supervisor ownership passed")
