import os,socket,ssl,struct,tempfile,subprocess
from pathlib import Path
root = Path(__file__).resolve().parents[1]
p = root/'macos/Payload'
profile=subprocess.check_output(['sh',p/'render-profile.sh',p,p/'default-lists',p/'ipset-none.txt','general','ws-disorder','12','12'])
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
   def send_tcp(seq,flags,data,port=55432):
    tcp=struct.pack('!HHIIBBHHH',port,443,seq,1,80,flags,65535,0,0)+data
    ip=struct.pack('!BBHHHBBH4s4s',69,0,20+len(tcp),1,0,64,6,0,socket.inet_aton('192.0.2.1'),socket.inet_aton('192.0.2.2'))
    tun.send(struct.pack('!I',socket.AF_INET)+ip+tcp)
   send_tcp(1000,2,b'')
   assert link.recv(65535)[33] == 2
   hello=ssl.MemoryBIO()
   conn=ssl.create_default_context().wrap_bio(ssl.MemoryBIO(),hello,server_hostname='test.googlevideo.com')
   try:conn.do_handshake()
   except ssl.SSLWantReadError:pass
   payload=hello.read()
   send_tcp(1001,24,payload)
   # The first ClientHello teaches the hostname cache. A new SYN to the
   # same destination must receive the window from the GooglevideoWS profile.
   import time
   time.sleep(.05)
   link.setblocking(False)
   try:
    while link.recv(65535):pass
   except BlockingIOError:pass
   link.settimeout(4)
   send_tcp(2000,2,b'',55433)
   syn=link.recv(65535)
   assert struct.unpack_from('!H',syn,34)[0]==1, syn.hex()
   print('Googlevideo WS: cached-host SYN advertises window 1.')
  finally:
   proc.terminate();proc.wait(timeout=5)
