import os,socket,ssl,struct,tempfile,subprocess
from pathlib import Path
root = Path(__file__).resolve().parents[1]
p = root/'macos/Payload'
profile=subprocess.check_output(['sh',p/'render-profile.sh',p,p/'default-lists',p/'ipset-none.txt','general','disabled','12','12'])
tun,child=socket.socketpair(type=socket.SOCK_DGRAM)
link,wire=socket.socketpair(type=socket.SOCK_DGRAM)
link.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,262144)
wire.setsockopt(socket.SOL_SOCKET,socket.SO_SNDBUF,262144)
link.settimeout(4)
with tempfile.NamedTemporaryFile() as config:
 config.write(b'--debug=1\n'+profile);config.flush()
 with tempfile.TemporaryFile() as log:
  proc=subprocess.Popen([root/'build/macos/test-engine','@'+config.name],stdout=log,stderr=log,pass_fds=(child.fileno(),wire.fileno()),env={**os.environ,'TEST_TUN':str(child.fileno()),'TEST_LINK':str(wire.fileno()),'ZAPRET_IFACE':'en0'})
  try:
   def send_tcp(seq,flags,data):
    tcp=struct.pack('!HHIIBBHHH',55432,443,seq,1,80,flags,65535,0,0)+data
    ip=struct.pack('!BBHHHBBH4s4s',69,0,20+len(tcp),1,0,64,6,0,socket.inet_aton('192.0.2.1'),socket.inet_aton('192.0.2.2'))
    tun.send(struct.pack('!I',socket.AF_INET)+ip+tcp)
   send_tcp(1000,2,b'')
   assert link.recv(65535)[33] == 2
   hello=ssl.MemoryBIO()
   conn=ssl.create_default_context().wrap_bio(ssl.MemoryBIO(),hello,server_hostname='discord.com')
   try:conn.do_handshake()
   except ssl.SSLWantReadError:pass
   payload=hello.read()
   send_tcp(1001,24,payload)
   frames=[link.recv(65535) for _ in range(2)]
   def body(frame):return frame[20+(frame[32]>>4)*4:]
   assert any(body(frame).endswith(payload[1:]) for frame in frames)
   assert any(body(frame).endswith(payload[:1]) for frame in frames)
   print(f'Discord TLS ClientHello, {len(payload)} bytes, split into two segments.')
   stun=struct.pack('!HHI',1,0,0x2112a442)+bytes(range(12))
   udp=struct.pack('!HHHH',50002,50000,8+len(stun),0)+stun
   ip=struct.pack('!BBHHHBBH4s4s',69,0,20+len(udp),2,0,64,17,0,socket.inet_aton('192.0.2.1'),socket.inet_aton('192.0.2.2'))
   tun.send(struct.pack('!I',socket.AF_INET)+ip+udp)
   frames=[]
   while len(frames)<7:
    try:frames.append(link.recv(65535)[28:])
    except socket.timeout:break
   print("UDP lengths",list(map(len,frames)))
   fake=(p/'bin/ACTIVE_DISCORD_UDP.bin').read_bytes()
   assert frames.count(fake)==6 and frames.count(stun)==1
   print('Discord Voice/STUN: six configured datagrams and the original.')
  finally:
   proc.terminate();proc.wait(timeout=5)
