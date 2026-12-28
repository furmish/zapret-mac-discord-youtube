import os,subprocess,tempfile,itertools,sys
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
ROOT = Path(__file__).resolve().parents[1]
P = Path(os.environ.get('PAYLOAD', ROOT/'macos/Payload')).resolve()
E=Path(sys.argv[1] if len(sys.argv)>1 else ROOT/'build/macos/utunws').resolve()
source = (P/'test-strategies.sh').read_text()
audit = source[source.index('voice_fake_sequences()'):source.index('game_filter_udp_covers_voice()')]
def test(case):
 f,ws,game=case
 args=['/bin/sh',str(P/'render-profile.sh'),str(P),str(P/'default-lists'),str(P/'default-lists/ipset-all.txt'),f,ws,*game]
 profile=subprocess.check_output(args)
 assert profile.count(b'--name="discord_voice"\n') == 1
 assert profile.count(b'--name="discord_voice_alt"\n') == 1
 if ws == 'disabled' and game == ('12', '12'):
  seq = subprocess.check_output(['/bin/sh','-c',audit+'voice_fake_sequences /dev/stdin'], input=profile)
  assert len(seq.split()) == 2 and seq.strip() != b'- -', (case,seq)
 with tempfile.NamedTemporaryFile() as cfg:
  # Offline mode enters the same Lua initializer used during service startup.
  cfg.write(profile+b'\n--intercept=0\n--lua-init="os.exit(42)"\n');cfg.flush()
  r=subprocess.run([E,'@'+cfg.name],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=10)
  if r.returncode!=42:raise ValueError((case,r.returncode,r.stdout[-2000:]))
cases=list(itertools.product([s.split('\t')[0] for s in (P/'strategies.tsv').read_text().splitlines()],['disabled','ws-disorder','ws-disorder2','ws-fake'],[('12','12'),('1024-65535','12'),('12','1024-65535'),('1024-65535','1024-65535')]))
with ThreadPoolExecutor(6) as pool:list(pool.map(test,cases))
print('Passed',len(cases),'profile/WS/game combinations')
