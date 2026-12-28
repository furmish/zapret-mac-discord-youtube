"""Exercise supervisor transitions without changing routes, PF or launchd."""
from pathlib import Path
import subprocess
import tempfile

payload = Path(__file__).resolve().parents[1] / "macos/Payload"
network = (payload / "network.sh").read_text()
for command in ("/sbin/route", "/sbin/ifconfig", "/usr/sbin/arp", "/sbin/ping"):
    network = network.replace(command, "mock_" + Path(command).name)

network = network.replace('"${SOURCE:-$BASE}/bin/network-watch" --link', 'mock_link')
mocks = """
mock_link() {
    [ "$active" = active ] || return 1
    echo "02:00:00:00:00:01 $mtu $ip"
}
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
    output = run("set -eu\n" + network.replace("IFS= read -r event <&5", "read_event") + mocks + """
WAIT_FILE=$1
step=0
WATCHDOG_PID=
start_watch() {
    WATCHDOG_PID=mock
    exec 5<<EOF
check
check
network
wake
check
network
EOF
}
stop_watch() { exec 5<&-; }
read_event() {
    IFS= read -r event <&5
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
    status = status.replace("/sbin/pfctl", "false").replace("/bin/launchctl", "mock_job").replace("/usr/bin/pgrep", "false")
    status = 'mock_job() { echo "    pid = 1234"; }\n' + status
    for marker, code in (("1234 network", 12), ("1234 vpn", 13),
                         ("1233 vpn", 11), ("1234 invalid", 11)):
        waiting.write_text(marker + "\n")
        run(status, expected=code)
    run(status.replace('echo "    pid = 1234"', "return 1"), expected=10)
print("network wait, resume and supervisor ownership passed")

# Compare two route/link snapshots including missing ARP and changed IPv6.
run("set -eu\n" + network + mocks + """
iface=en0
network_available
GATEWAY6=
GATEWAY6_MAC=
gateway6_on_interface() { echo "$v6"; }
gateway6_mac() { echo "$v6mac"; }
v6=
v6mac=
same_network wake
for change in iface=utun3 iface=en1 gateway=10.0.0.2 ip=10.0.0.6 mtu=1420 \
              mac=01:02:03:04:05:06 v6=fe80::1 active=inactive; do
    if (export "$change"; same_network network); then echo "$change"; exit 1; fi
done
mac='(incomplete)'
same_network check
if same_network wake; then exit 2; fi
mac=$GATEWAY_MAC
v6=fe80::1
GATEWAY6=$v6
v6mac=11:22:33:44:55:66
GATEWAY6_MAC=$v6mac
same_network network
v6mac=11:22:33:44:55:67
if same_network network; then exit 3; fi
""")
print("route, address, MTU and neighbour changes passed")

# A readiness marker can disappear while PF is being queried. Use the shell's
# own PID to exercise kill -0 without starting or signalling a real engine.
with tempfile.TemporaryDirectory() as temp:
    check = (payload / "status.sh").read_text().replace("/var/run/", temp + "/")
    for command in ["/bin/launchctl", "/usr/bin/pgrep", "/sbin/ifconfig", "/sbin/pfctl", "/bin/ps"]:
        check = check.replace(command, "mock_" + Path(command).name)
    setup = r'''
cd "$1" || exit 99
echo $$ > zapret-macos.ready
echo $$ > zapret-macos.engine.pid
mock_launchctl() { echo 'pid = 1234'; }
mock_ps() { echo 1234; }
mock_pgrep() { echo $$; }
mock_ifconfig() { echo 'inet 10.77.0.1 --> 10.77.0.2'; }
mock_pfctl() {
    case "$1" in
      -s) echo 'Status: Enabled' ;;
      -sr) echo 'anchor "com.apple/*" all' ;;
      -a)
        if [ "$scenario" = restart ]; then rm zapret-macos.ready; fi
        echo 'pass out route-to (utun50 10.77.0.2) inet proto tcp from any to any'
        if [ "$scenario" != missing ]; then
            echo 'pass out route-to (utun50 10.77.0.2) inet proto udp from any to any'
        fi ;;
    esac
}
'''
    for scenario, expected in [('active', 0), ('restart', 11), ('missing', 11)]:
        run('scenario=' + scenario + '\n' + setup + check, temp, expected=expected)
print("Status: ready, lost readiness during PF snapshot and missing UDP rules OK.")
