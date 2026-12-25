# Runs commands the way run_command does: the app's own wrapper typed into a
# login shell on a pty, and the app's own parser for the output.
import threading,os,pty,select,shutil,time,fcntl,termios,struct,signal,json,subprocess,sys,tempfile
def run(sh,home,line,delay,limit=30):
    pid,fd=pty.fork()
    if pid==0:
        os.environ.update(TERM='xterm-256color',HOME=home); os.chdir(home); os.execv(sh,[sh,'-l'])
    fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack('HHHH',50,250,0,0))
    time.sleep(delay); buf=b''; t0=time.time(); end=t0+limit; T=[]
    ready=threading.Event()
    def feed():
        data=line[0].encode()
        try:
            while data: data=data[os.write(fd,data):]
            ready.wait(); data=line[1].encode()
            while data: data=data[os.write(fd,data):]
        except OSError: pass
    threading.Thread(target=feed,daemon=True).start()
    while time.time()<end and b'RDMCP_deadbeef_E' not in buf:
        r=select.select([fd],[],[],.2)[0]
        if r:
            try: b=os.read(fd,65536)
            except OSError: break
            if not b: break
            buf+=b; T.append((round(time.time()-t0,2),len(buf)))
            if b'RDMCP_deadbeef_R' in buf: ready.set()
    time.sleep(.1)
    if select.select([fd],[],[],.1)[0]:
        try: buf+=os.read(fd,65536)
        except OSError: pass
    try: os.kill(pid,signal.SIGKILL)
    except OSError: pass
    x=buf.decode(errors='replace')
    if T and T[-1][0]>5 or 'RDMCP_deadbeef_E' not in x: sys.stderr.write('SLOW %s read %s\n'%(line[1][:20].encode(),T[-12:]))
    return x
if sys.argv[1:2]==['--one']:
    a=json.load(sys.stdin); print(json.dumps(run(*a)),flush=True); os._exit(0)
from concurrent.futures import ThreadPoolExecutor
long=lambda k:('echo '+'x'*60+' >/dev/null\n')*(k//72)+'echo L'
CK=subprocess.run(['cksum'],input=('abc\tdef \\n \\\\ %s $x `y` "\'! ľ😀\n'*250).encode(),capture_output=True).stdout.decode().strip()
EXACT={'blank','osc','oscout'}
C=[('blank','printf "\\n\\nhello  \\n\\n"',0,'\n\nhello  \n\n'),('osc',"printf '\\033]0;hello'",0,''),('oscout',"echo a; printf '\\033Phello'; exit 7",7,'a\n'),('echo',"echo 'a b'",0,'a b'),('exit','exit 3',3,''),('errexit','set -e; false; echo no',1,''),('fails','false',1,''),('exec','exec sh -c "exit 4"',4,''),('lines','echo 1\r\nfalse',1,'1'),('stdin','cat',0,''),
 ('stderr','echo e >&2; exit 5',5,'e'),('syntax','if',None,None),('bang','echo "a!b"',0,'a!b'),('tab','printf "a\\tb"; echo "x\ty"',0,None),('utf8','echo ľščť',0,'ľščť'),
 ('backsl','printf "%s" "a\\\\nb"',0,'a\\nb'),('bg','sleep 30 & echo bg',0,None),('vars','__n=1;__c=9;__s=8;echo v',0,'v'),
 ('900',long(900),0,'L'),('4500',long(4500),0,'L'),('7900',long(7900),0,'L'),('sum',"cat <<'E' | cksum\n"+('abc\tdef \\n \\\\ %s $x `y` "\'! ľ😀\n'*250)+'E',0,CK),
 ('oneline','echo '+'x'*7900+' | wc -c | tr -d " "',0,'7901'),('quotes','echo '+'"\'"'*1500+' | wc -c | tr -d " "',0,'1501'),('emoji','echo '+'😀ľ'*1500+' | wc -c | tr -d " "',0,'9001')]
t=tempfile.mkdtemp()
def dart(mode,x):
    json.dump(x,open(t+'/i','w')); subprocess.run(['dart','run','.github/mcp_shell.dart',mode,t+'/i',t+'/o'],check=True); return json.load(open(t+'/o'))
wrapped=dart('wrap',[c[1] for c in C])
plain=t+'/plain'; rc=t+'/rc'; se=t+'/se'
for h in(plain,rc,se): os.mkdir(h)
for f in('.zshrc','.profile'): open(se+'/'+f,'w').write('set -e\n')
open(rc+'/.zshrc','w').close()
todo=[(s,hn,h,d,c,w) for s in('bash','zsh','dash','sh') if shutil.which(s) for hn,h in((('new user',plain),('zshrc',rc),('set -e',se)) if s=='zsh' else (('',plain),('set -e',se))) for d in((0,0,0,1.0) if hn=='new user' else (0,1.0)) for c,w in zip(C,wrapped)]
def one(x):
    s,hn,h,d,c,w=x
    try:
        q=subprocess.run([sys.executable,__file__,'--one'],input=json.dumps([shutil.which(s),h,w,d]),capture_output=True,text=True,timeout=45); o=json.loads(q.stdout)
        if q.stderr: print(s,hn,d,c[0],q.stderr.strip()[-700:],flush=True)
    except (subprocess.TimeoutExpired,ValueError) as e: o='HARNESS '+repr(e)[:80]
    if 'RDMCP_deadbeef_E' not in o: print('raw',s,hn,d,c[0],len(w[1]),repr(o[:300])+' ... '+repr(o[-160:]),flush=True)
    return o
with ThreadPoolExecutor(4) as ex: raw=list(ex.map(one,todo))
bad=0
for (s,hn,h,d,c,w),r,(code,out) in zip(todo,raw,dart('parse',raw)):
    ok=(code==c[2] if c[2] is not None else code not in(None,0)) and (c[3] is None or (out if c[0] in EXACT else out.strip())==c[3])
    bad+=not ok
    if not ok or c[0] in('tab','bg','syntax'): print('ok  ' if ok else 'FAIL',s,hn,d,c[0],code,repr(out[:80]),'' if ok else repr(r[-200:]))
print(len(todo),'cases,',bad,'failed'); sys.exit(bad>0)
