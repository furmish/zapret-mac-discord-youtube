import os,re,socket,struct,sys,tempfile,subprocess,time
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parent))
from clienthello import client_hello

root = Path(__file__).resolve().parents[1]
p = root/'macos/Payload'
FAKE_DISCORD = (p/'bin/ACTIVE_DISCORD_UDP.bin').read_bytes()
FAKE_GAME = (p/'bin/ACTIVE_GAME_UDP.bin').read_bytes()
# 66.22.176.0/24 is in default-lists/ipset-all.txt, so IPSet loaded matches it.
VOICE_IP = '66.22.176.5'
# Discord voice servers observed on Cloudflare (104.29.0.0/16).
CLOUDFLARE_VOICE_IP = '104.29.132.139'
VOICE_PORT = 50000
GAME_PORT = 27015
ALT_VOICE_PORT = 56000
IPDISC = b'\x00\x01\x00\x46'+b'\x00'*70
STUN = struct.pack('!HHI',1,0,0x2112a442)+bytes(range(12))
# Encrypted Discord voice media is an unknown L7 payload. The leading
# bytes look like RTP version 2, payload type 120 (Opus), so the real
# engine cannot mistake this for a known protocol.
MEDIA = bytes([0x80,0x78])+bytes((i*37+11)&0xff for i in range(158))
MEDIA_AFTER = bytes([0x80,0x78])+bytes((i*53+29)&0xff for i in range(158))
GAME_MEDIA = bytes((i*17+3)&0xff for i in range(60))
GAME_MODES = {
    'disabled': ('12','12'),
    'tcp': ('1024-65535','12'),
    'udp': ('12','1024-65535'),
    'all': ('1024-65535','1024-65535'),
}
BLOB_FILES = dict(re.findall(
    r'^\s*(\w+)\s*=\s*"([^"]+)"',
    (p/'lua/blobs.lua').read_text(), re.M))
BLOBS = {name:(p/'bin'/filename).read_bytes() for name,filename in BLOB_FILES.items()}


def render(strategy, ipset, game_tcp='12', game_udp='12'):
    ipset_path = Path(ipset)
    if not ipset_path.is_absolute():
        ipset_path = p / ipset_path
    return subprocess.check_output([
        'sh',str(p/'render-profile.sh'),str(p),str(p/'default-lists'),
        str(ipset_path),strategy,'disabled',game_tcp,game_udp,
    ])


def render_mode(strategy, mode, ipset='default-lists/ipset-all.txt'):
    game_tcp,game_udp = GAME_MODES[mode]
    return render(strategy,ipset,game_tcp,game_udp)


def ipv4_packet(proto, payload, sport, dport, seq=0, flags=0, dst='192.0.2.2', ident=1):
    if proto == 6:
        l4 = struct.pack('!HHIIBBHHH',sport,dport,seq,1,80,flags,65535,0,0)+payload
    else:
        l4 = struct.pack('!HHHH',sport,dport,8+len(payload),0)+payload
    ip = struct.pack('!BBHHHBBH4s4s',69,0,20+len(l4),ident,0,64,proto,0,
                     socket.inet_aton('192.0.2.1'),socket.inet_aton(dst))
    return struct.pack('!I',socket.AF_INET)+ip+l4


def recv_udp(link, timeout=0.6, expect=None, quiet=0.04):
    if expect is None:
        link.settimeout(timeout)
        frames = []
        while True:
            try:
                frames.append(link.recv(65535)[28:])
            except socket.timeout:
                break
        return frames
    frames = []
    deadline = time.monotonic()+timeout
    while len(frames) < expect:
        remaining = deadline-time.monotonic()
        if remaining <= 0:
            break
        link.settimeout(remaining)
        try:
            frames.append(link.recv(65535)[28:])
        except socket.timeout:
            break
    if len(frames) >= expect:
        while True:
            link.settimeout(quiet)
            try:
                frames.append(link.recv(65535)[28:])
            except socket.timeout:
                break
    return frames


def run_engine(profile, scenario, label=''):
    tun,child = socket.socketpair(type=socket.SOCK_DGRAM)
    link,wire = socket.socketpair(type=socket.SOCK_DGRAM)
    link.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,262144)
    wire.setsockopt(socket.SOL_SOCKET,socket.SO_SNDBUF,262144)
    failure = None
    with tempfile.NamedTemporaryFile() as config, tempfile.TemporaryFile() as log:
        config.write(b'--debug=1\n'+profile)
        config.flush()
        proc=subprocess.Popen([root/'build/macos/test-engine','@'+config.name],
            stdout=log,stderr=log,pass_fds=(child.fileno(),wire.fileno()),
            env={**os.environ,'TEST_TUN':str(child.fileno()),'TEST_LINK':str(wire.fileno()),
                 'ZAPRET_IFACE':'en0'})
        try:
            scenario(tun,link)
        except Exception as exc:
            failure = exc
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            for sock in (tun,child,link,wire):
                sock.close()
        if failure is not None:
            log.seek(0)
            engine_log = log.read().decode(errors='replace')[-3000:]
            prefix = f'{label}: ' if label else ''
            raise AssertionError(f'{prefix}{failure}\nengine log:\n{engine_log}') from failure


def profile_blocks(profile):
    blocks = []
    current = []
    for raw in profile.splitlines():
        line = raw.strip()
        if line == '--new':
            if current:
                blocks.append(current)
            current = []
        elif line:
            current.append(line)
    if current:
        blocks.append(current)
    return blocks


def block_name(block):
    for line in block:
        m = re.match(r'^--name="(.*)"$',line)
        if m:
            return m.group(1)
    return None


def find_block(blocks, name):
    found = [block for block in blocks if block_name(block) == name]
    assert len(found) == 1, (name,len(found))
    return found[0]


def payload_filter_matches(cls, filter_text):
    if not filter_text:
        return True
    neg = filter_text.startswith('~')
    text = filter_text[1:] if neg else filter_text
    items = text.split(',')
    matched = ('all' in items or cls in items or
               ('known' in items and cls not in ('unknown','empty')))
    return not matched if neg else matched


def port_filter_matches(filter_text, port):
    neg = filter_text.startswith('~')
    text = filter_text[1:] if neg else filter_text
    matched = False
    for item in text.split(','):
        if not item:
            continue
        if item == '*':
            matched = True
            break
        if '-' in item:
            lo,hi = item.split('-',1)
            if int(lo) <= port <= int(hi):
                matched = True
                break
        elif int(item) == port:
            matched = True
            break
    return not matched if neg else matched


def parse_lua_call(line):
    text = line[len('--lua-desync='):]
    parts = text.split(':')
    func = parts[0]
    args = {}
    for part in parts[1:]:
        if '=' in part:
            key,value = part.split('=',1)
            args[key] = value
        elif part:
            args[part] = ''
    return func,args


def simulate_block(block, cls, payload):
    """Expected outgoing payloads for one UDP packet through a profile."""
    cfilter = ''
    fakes = []
    original = payload
    for line in block:
        if line.startswith('--payload='):
            cfilter = line[len('--payload='):]
        elif line.startswith('--lua-desync='):
            func,args = parse_lua_call(line)
            if not payload_filter_matches(cls,cfilter):
                continue
            inner = args.get('payload','known')
            if not payload_filter_matches(cls,inner):
                continue
            if func in ('fake', 'game_fake'):
                blob = args.get('blob')
                if blob not in BLOBS:
                    raise AssertionError(f'unknown blob {blob!r}')
                repeats = int(args.get('repeats','1'))
                fakes.extend([BLOBS[blob]]*repeats)
            elif func == 'udplen':
                length = len(original)
                low = int(args['min']) if 'min' in args else None
                high = int(args['max']) if 'max' in args else None
                if low is not None and length < low:
                    continue
                if high is not None and length > high:
                    continue
                inc = int(args.get('increment','2'))
                if inc > 0:
                    pattern = b'\x00'
                    if 'pattern' in args:
                        name = args['pattern']
                        if name.startswith('0x'):
                            pattern = bytes.fromhex(name[2:])
                        else:
                            pattern = BLOBS[name]
                    original = original + pattern*inc
                elif inc < 0 and length+inc >= 1:
                    original = original[:length+inc]
    return fakes+[original]


def expected_for_profile(profile):
    blocks = profile_blocks(profile.decode())
    voice = find_block(blocks,'Discord Voice')
    game_filter = find_block(blocks,'GameFilter UDP')
    ipdisc = simulate_block(voice,'discord_ip_discovery',IPDISC)
    stun = simulate_block(voice,'stun',STUN)
    udp_filters = [line[len('--filter-udp='):] for line in game_filter
                   if line.startswith('--filter-udp=')]
    if udp_filters and port_filter_matches(udp_filters[-1],GAME_PORT):
        game = simulate_block(game_filter,'unknown',GAME_MEDIA)
    else:
        game = [GAME_MEDIA]
    return ipdisc,stun,game


def send_udp(tun,link,payload,sport,dport,expect,ident,dst=VOICE_IP):
    tun.send(ipv4_packet(17,payload,sport,dport,dst=dst,ident=ident))
    return recv_udp(link,expect=expect)


def check_frames(name,frames,expected,voice_flow=False):
    if voice_flow and any(frame == FAKE_GAME for frame in frames):
        raise AssertionError(
            f'{name}: voice flow received ACTIVE_GAME: '
            f'lengths={list(map(len,frames))}')
    if frames != expected:
        raise AssertionError(
            f'{name}: got {len(frames)} frames, lengths={list(map(len,frames))}; '
            f'expected {len(expected)} frames, lengths={list(map(len,expected))}')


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

    fakes = [FAKE_DISCORD]*6
    frames = send_udp(tun,link,IPDISC,50002,VOICE_PORT,7,2,dst='192.0.2.2')
    check_frames('ipdisc',frames,fakes+[IPDISC],voice_flow=True)
    frames = send_udp(tun,link,STUN,50003,VOICE_PORT,7,3,dst='192.0.2.2')
    check_frames('stun',frames,fakes+[STUN],voice_flow=True)
    frames = send_udp(tun,link,MEDIA,50004,VOICE_PORT,1,4,dst='192.0.2.2')
    check_frames('media-fresh',frames,[MEDIA],voice_flow=True)
    frames = send_udp(tun,link,MEDIA_AFTER,50003,VOICE_PORT,1,5,dst='192.0.2.2')
    check_frames('media-flow',frames,[MEDIA_AFTER],voice_flow=True)
    print('Discord Voice: IP Discovery/STUN fakes and unchanged media OK.')


def check_all_strategies_voice_priority():
    # Known voice connections take precedence, without claiming every
    # unrelated UDP flow merely because its destination port overlaps.
    for line in (p/'strategies.tsv').read_text().splitlines():
        if not line.strip():
            continue
        strategy = line.split('\t')[0]
        profile = render(strategy,'default-lists/ipset-all.txt').decode()
        blocks = profile_blocks(profile)
        voice = find_block(blocks,'Discord Voice')
        assert '--filter-l7=discord,stun' in voice, strategy
        udp_filters = [item[len('--filter-udp='):] for item in voice
                       if item.startswith('--filter-udp=')]
        assert udp_filters, strategy
        for port in (19294,19295,19344,50000,50100):
            assert any(port_filter_matches(f,port) for f in udp_filters), (strategy,port)
        names = [block_name(block) for block in blocks]
        assert names.index('Discord Voice') < names.index('GameFilter UDP'), strategy
    print('All strategies prioritize known Discord/STUN traffic before GameFilter UDP.')


def voice_and_game_strategy(ipdisc_expected,stun_expected,game_expected):
    def scenario(tun,link):
        frames = send_udp(tun,link,MEDIA,50010,VOICE_PORT,1,1)
        check_frames('media-fresh',frames,[MEDIA],voice_flow=True)

        # STUN arriving later on a flow that started with unrecognised media
        # must still get the Discord Voice fakes, and later media is untouched.
        frames = send_udp(tun,link,STUN,50010,VOICE_PORT,
                          len(stun_expected),6)
        check_frames('stun-after-media',frames,stun_expected,voice_flow=True)
        frames = send_udp(tun,link,MEDIA_AFTER,50010,VOICE_PORT,1,7)
        check_frames('media-after-stun',frames,[MEDIA_AFTER],voice_flow=True)

        frames = send_udp(tun,link,IPDISC,50011,VOICE_PORT,
                          len(ipdisc_expected),2)
        check_frames('ipdisc',frames,ipdisc_expected,voice_flow=True)
        frames = send_udp(tun,link,MEDIA_AFTER,50011,VOICE_PORT,1,8)
        check_frames('media-after-ipdisc',frames,[MEDIA_AFTER],voice_flow=True)

        frames = send_udp(tun,link,STUN,50012,VOICE_PORT,
                          len(stun_expected),3)
        check_frames('stun',frames,stun_expected,voice_flow=True)

        frames = send_udp(tun,link,MEDIA_AFTER,50012,VOICE_PORT,1,4)
        check_frames('media-flow',frames,[MEDIA_AFTER],voice_flow=True)

        frames = send_udp(tun,link,GAME_MEDIA,50013,GAME_PORT,
                          len(game_expected),5)
        check_frames('game-port',frames,game_expected)
        frames = send_udp(tun,link,GAME_MEDIA,50014,VOICE_PORT,
                          len(game_expected),9)
        check_frames('game-overlapping-voice-port',frames,game_expected)

        frames = send_udp(tun,link,IPDISC,50015,ALT_VOICE_PORT,
                          len(ipdisc_expected),10)
        check_frames('alternate-voice-port',frames,ipdisc_expected,voice_flow=True)
        frames = send_udp(tun,link,MEDIA_AFTER,50015,ALT_VOICE_PORT,1,11)
        check_frames('media-alternate-voice-port',frames,[MEDIA_AFTER],voice_flow=True)

        frames = send_udp(tun,link,IPDISC,50016,ALT_VOICE_PORT,
                          len(ipdisc_expected),12,dst=CLOUDFLARE_VOICE_IP)
        check_frames('cloudflare-voice-port',frames,ipdisc_expected,voice_flow=True)
        frames = send_udp(tun,link,MEDIA_AFTER,50016,ALT_VOICE_PORT,1,13,
                          dst=CLOUDFLARE_VOICE_IP)
        check_frames('media-cloudflare-voice-port',frames,[MEDIA_AFTER],voice_flow=True)
    return scenario


def run_all_strategies_and_game_modes():
    strategies = [line.split('\t')[0]
                  for line in (p/'strategies.tsv').read_text().splitlines()
                  if line.strip()]
    modes = tuple(GAME_MODES)
    for strategy in strategies:
        for mode in modes:
            profile = render_mode(strategy,mode)
            ipdisc,stun,game = expected_for_profile(profile)
            if mode in ('udp','all'):
                assert game[-1] == GAME_MEDIA and game.count(GAME_MEDIA) == 1
                assert len(game) > 1, (strategy,mode)
            else:
                assert game == [GAME_MEDIA], (strategy,mode)
            run_engine(profile,voice_and_game_strategy(ipdisc,stun,game),
                       f'{strategy} [{mode}]')
    print(f'All {len(strategies)} strategies x {len(modes)} Game Filter modes: '
          'voice IP Discovery/STUN, media and GameFilter UDP checks OK.')


def check_ipset_modes():
    def scenario(expected):
        def packet(tun,link):
            frames = send_udp(tun,link,GAME_MEDIA,50013,GAME_PORT,
                              len(expected),1,dst='192.0.2.2')
            check_frames('ipset-mode',frames,expected)
        return packet

    any_profile = render('general','ipset-any.txt',game_udp='1024-65535')
    _,_,game_expected = expected_for_profile(any_profile)
    run_engine(any_profile,scenario(game_expected),'IPSet Any')
    run_engine(render('general','ipset-none.txt',game_udp='1024-65535'),
               scenario([GAME_MEDIA]),'IPSet None')
    with tempfile.NamedTemporaryFile() as ipset:
        ipset.write(b'# no addresses\ninvalid-address\n')
        ipset.flush()
        profile = render('general',ipset.name,game_udp='1024-65535')
        run_engine(profile,scenario([GAME_MEDIA]),'IPSet invalid or empty')
    print('IPSet Any, None and invalid populated list: OK.')


check_all_strategies_voice_priority()
check_ipset_modes()
run_engine(render('general','ipset-none.txt'), tls_and_voice, 'general TLS')
run_all_strategies_and_game_modes()
