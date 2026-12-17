import os,socket,struct,sys,tempfile,subprocess
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from clienthello import client_hello

root = Path(__file__).resolve().parents[1]
p = root/'macos/Payload'
FAKE_DISCORD = (p/'bin/ACTIVE_DISCORD_UDP.bin').read_bytes()
FAKE_GAME = (p/'bin/ACTIVE_GAME_UDP.bin').read_bytes()
# 66.22.176.0/24 is in default-lists/ipset-all.txt, so IPSet loaded matches it.
VOICE_IP = '66.22.176.5'
STUN = struct.pack('!HHI',1,0,0x2112a442)+bytes(range(12))


def render(strategy, ipset, game_tcp='12', game_udp='12'):
    ipset_path = Path(ipset)
    if not ipset_path.is_absolute():
        ipset_path = p / ipset_path
    return subprocess.check_output([
        'sh',str(p/'render-profile.sh'),str(p),str(p/'default-lists'),
        str(ipset_path),strategy,'disabled',game_tcp,game_udp,
    ])


def ipv4_packet(proto, payload, sport, dport, seq=0, flags=0, dst='192.0.2.2', ident=1):
    if proto == 6:
        l4 = struct.pack('!HHIIBBHHH',sport,dport,seq,1,80,flags,65535,0,0)+payload
    else:
        l4 = struct.pack('!HHHH',sport,dport,8+len(payload),0)+payload
    ip = struct.pack('!BBHHHBBH4s4s',69,0,20+len(l4),ident,0,64,proto,0,
                     socket.inet_aton('192.0.2.1'),socket.inet_aton(dst))
    return struct.pack('!I',socket.AF_INET)+ip+l4


def recv_udp(link, timeout=0.6):
    link.settimeout(timeout)
    frames = []
    while True:
        try:
            frames.append(link.recv(65535)[28:])
        except socket.timeout:
            break
    return frames


def run_engine(profile, scenario):
    tun,child = socket.socketpair(type=socket.SOCK_DGRAM)
    link,wire = socket.socketpair(type=socket.SOCK_DGRAM)
    link.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,262144)
    wire.setsockopt(socket.SOL_SOCKET,socket.SO_SNDBUF,262144)
    link.settimeout(4)
    with tempfile.NamedTemporaryFile() as config:
        config.write(b'--debug=1\n'+profile)
        config.flush()
        with tempfile.TemporaryFile() as log:
            proc=subprocess.Popen([root/'build/macos/test-engine','@'+config.name],
                stdout=log,stderr=log,pass_fds=(child.fileno(),wire.fileno()),
                env={**os.environ,'TEST_TUN':str(child.fileno()),'TEST_LINK':str(wire.fileno()),
                     'ZAPRET_IFACE':'en0'})
            try:
                scenario(tun,link)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                for sock in (tun,child,link,wire):
                    sock.close()


def tls_and_voice(tun, link):
    def send_tcp(seq,flags,data):
        tun.send(ipv4_packet(6,data,55432,443,seq=seq,flags=flags))
    send_tcp(1000,2,b'')
    assert link.recv(65535)[33] == 2
    payload=client_hello('discord.com')
    send_tcp(1001,24,payload)
    frames=[link.recv(65535) for _ in range(2)]
    def body(frame):return frame[20+(frame[32]>>4)*4:]
    assert any(body(frame).endswith(payload[1:]) for frame in frames)
    assert any(body(frame).endswith(payload[:1]) for frame in frames)
    print(f'Discord TLS ClientHello, {len(payload)} bytes, split into two segments.')
    tun.send(ipv4_packet(17,STUN,50002,50000))
    frames=recv_udp(link)
    print('UDP lengths',list(map(len,frames)))
    assert frames.count(FAKE_DISCORD)==6 and frames.count(STUN)==1
    print('Discord Voice/STUN: six configured datagrams and the original.')


def loaded_ipset_with_game_filter(tun, link):
    # With IPSet loaded and GameFilter UDP covering the voice ports, a voice
    # flow whose first packet is not yet recognised as DISCORD/STUN must not
    # fall into GameFilter UDP (12 x ACTIVE_GAME) and lose outgoing audio.
    media = bytes(range(60))
    tun.send(ipv4_packet(17,media,50010,50000,dst=VOICE_IP,ident=2))
    frames = recv_udp(link)
    assert frames == [media], (len(frames), list(map(len,frames)))

    # The flow belongs to Discord Voice; a later STUN packet still gets the
    # six Discord Voice fakes, and media after it passes untouched.
    tun.send(ipv4_packet(17,STUN,50010,50000,dst=VOICE_IP,ident=3))
    frames = recv_udp(link)
    assert frames.count(FAKE_DISCORD)==6 and frames.count(STUN)==1, list(map(len,frames))
    tun.send(ipv4_packet(17,media,50010,50000,dst=VOICE_IP,ident=4))
    assert recv_udp(link) == [media]

    # A fresh flow that starts with STUN still gets its configured fakes.
    tun.send(ipv4_packet(17,STUN,50011,50000,dst=VOICE_IP,ident=5))
    frames = recv_udp(link)
    assert frames.count(FAKE_DISCORD)==6 and frames.count(STUN)==1, list(map(len,frames))

    # GameFilter UDP must keep working for actual game ports in the ipset.
    tun.send(ipv4_packet(17,media,50012,27015,dst=VOICE_IP,ident=6))
    frames = recv_udp(link)
    assert len(frames)==13 and frames[-1]==media and all(f==FAKE_GAME for f in frames[:-1]), \
        (len(frames), list(map(len,frames)))
    print('IPSet loaded + GameFilter UDP: Discord voice stays with Discord Voice, games keep fakes.')


def check_all_strategies_claim_voice_ports():
    # Every strategy must let Discord Voice win on its UDP ports before
    # GameFilter UDP is considered, including before L7 discovery.
    for line in (p/'strategies.tsv').read_text().splitlines():
        if not line.strip():
            continue
        strategy = line.split('\t')[0]
        rendered = render(strategy,'default-lists/ipset-all.txt').decode()
        assert '--filter-l7=discord,stun,unknown' in rendered, strategy
    print('All strategies claim unknown UDP payloads on Discord voice ports.')


check_all_strategies_claim_voice_ports()
run_engine(render('general','ipset-none.txt'), tls_and_voice)
for strategy in ('general', 'general-simple-fake'):
    run_engine(render(strategy,'default-lists/ipset-all.txt','1024-65535','1024-65535'),
               loaded_ipset_with_game_filter)
