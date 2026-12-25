# The same on Windows: the app's wrapper typed into powershell.exe on a ConPTY,
# and the app's parser for the output.
import re,json,os,subprocess,sys,tempfile,threading,time,hashlib
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
from conpty import Shell
sys.stdout.reconfigure(encoding='utf-8')
big=lambda ch:"$t='"+ch*7800+"'\n$h=[Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($t));\"$($t.Length) $([BitConverter]::ToString($h).Replace('-','').ToLower())\""
ans=lambda ch:'7800 '+hashlib.sha256((ch*7800).encode()).hexdigest()
E='$([char]27)'
C=[('echo',"'a b'",0,'a b\n'),('exit','exit 3',3,''),('blank','"";"";"hello";"";""',0,'\n\nhello\n\n\n'),('nonl','[Console]::Write("x")',0,'x'),
 ('fehu',"'';'';'hello  ';'\u013e\u0161\u010d \u6f22';''\n[Console]::Write([char]27+']0;hello');exit 7",7,'\n\nhello  \n\u013e\u0161\u010d \u6f22\n\n'),('fehu2',"'';'';'hello  ';'\u013e\u0161\u010d \u6f22';'';exit 7",7,'\n\nhello  \n\u013e\u0161\u010d \u6f22\n\n'),('nothing','$null',0,''),('utf8',"'ľščť 漢'",0,'ľščť 漢\n'),('osc','[Console]::Write("'+E+']0;hello")',0,''),('dcs','"a";[Console]::Write("'+E+'Phello");exit 7',7,'a\n'),
 ('native','cmd /c "echo err 1>&2 & exit 5"',5,None),('error','Get-Item C:\\nope',1,None),('count','1..120',0,''.join('%d\n'%i for i in range(1,121))),
 ('big',big('x'),0,ans('x')+'\n'),('cjk',big('漢'),0,ans('漢')+'\n')]
t=tempfile.mkdtemp()
def dart(mode,x):
    json.dump(x,open(t+'/i','w')); subprocess.run(['dart','run','.github/mcp_shell.dart',mode,t+'/i',t+'/o','win'],check=True,shell=True); return json.load(open(t+'/o',encoding='utf-8'))
def run(line):
    p=Shell('powershell.exe'); buf=[]; done=threading.Event()
    def rd():
        while not done.is_set():
            b=p.read(); buf.append(b)
            if not b or b'RDMCP_deadbeef_E' in b''.join(buf[-3:]): time.sleep(.2); done.set()
    threading.Thread(target=rd,daemon=True).start()
    t0=time.time(); p.write(line[0]); done.wait(150); took=time.time()-t0; p.close()
    if took>20: print('slow: %.0f s, input %d chars'%(took,len(line[0])))
    return b''.join(buf).decode(errors='replace')
w=dart('wrap',[c[1] for c in C])
todo=[(c,x) for n in range(2) for c,x in zip(C,w) if n==0 or c[0] not in('big','cjk')]
with ThreadPoolExecutor(3) as ex: raw=list(ex.map(lambda a:run(a[1]),todo))
# the console skips blank lines with a cursor move, so their number is not kept
flat=lambda t:re.sub('\n+','\n',t).strip('\n')
bad=0
for (c,x),r,(code,out) in zip(todo,raw,dart('parse',raw)):
    ok=code==c[2] and (c[3] is None or flat(out)==flat(c[3])); bad+=not ok
    if not ok or c[0] in('native','blank','fehu','fehu2'): print('ok  ' if ok else 'FAIL',c[0],code,repr(out[:160]),'RAW '+repr(r[r.rfind('RDMCP_deadbeef_B'):][:420]))
print(len(todo),'cases,',bad,'failed'); sys.stdout.flush(); os._exit(bad>0)
