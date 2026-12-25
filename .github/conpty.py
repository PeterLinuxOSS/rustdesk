# A shell on the pseudo console of Windows itself (kernel32), as RustDesk uses it.
import ctypes as c,os,threading
from ctypes import wintypes as w
k=c.WinDLL('kernel32',use_last_error=True); P=c.c_void_p
class SI(c.Structure): _fields_=[('cb',w.DWORD),('r',P),('d',P),('t',P)]+[(n,w.DWORD) for n in 'x y xs ys xc yc fa fl'.split()]+[('sw',w.WORD),('cr',w.WORD),('r2',P),('i',P),('o',P),('e',P)]
class SIX(c.Structure): _fields_=[('s',SI),('a',P)]
class PI(c.Structure): _fields_=[('p',P),('t',P),('pid',w.DWORD),('tid',w.DWORD)]
k.CreatePipe.argtypes=[P,P,P,w.DWORD]; k.CloseHandle.argtypes=[P]; k.ClosePseudoConsole.argtypes=[P]; k.ClosePseudoConsole.restype=None
k.CreatePseudoConsole.argtypes=[w._COORD,P,P,w.DWORD,P]; k.InitializeProcThreadAttributeList.argtypes=[P,w.DWORD,w.DWORD,P]
k.UpdateProcThreadAttribute.argtypes=[P,w.DWORD,c.c_size_t,P,c.c_size_t,P,P]
k.CreateProcessW.argtypes=[w.LPCWSTR,w.LPWSTR,P,P,w.BOOL,w.DWORD,P,w.LPCWSTR,P,P]
k.ReadFile.argtypes=k.WriteFile.argtypes=[P,P,w.DWORD,P,P]; k.TerminateProcess.argtypes=[P,w.UINT]
def ok(r):
    if not r: raise c.WinError(c.get_last_error())
class Shell:
    def __init__(s,cmd,rows=50,cols=250):
        a,b,d,e=P(),P(),P(),P(); ok(k.CreatePipe(c.byref(a),c.byref(b),None,0)); ok(k.CreatePipe(c.byref(d),c.byref(e),None,0))
        s.h=P(); r=k.CreatePseudoConsole(w._COORD(cols,rows),a,e,0,c.byref(s.h)); assert r==0,hex(r&0xffffffff)
        k.CloseHandle(a);k.CloseHandle(e); s.w,s.r=b,d
        n=c.c_size_t(); k.InitializeProcThreadAttributeList(None,1,0,c.byref(n)); s.al=c.create_string_buffer(n.value)
        ok(k.InitializeProcThreadAttributeList(s.al,1,0,c.byref(n))); ok(k.UpdateProcThreadAttribute(s.al,0,0x20016,s.h,c.sizeof(P),None,None))
        x=SIX(); x.s.cb=c.sizeof(x); x.s.fl=0x100; x.a=c.cast(s.al,P); s.pi=PI() # STARTF_USESTDHANDLES: do not inherit redirected ones
        ok(k.CreateProcessW(None,c.create_unicode_buffer(cmd),None,None,False,0x80000,None,None,c.byref(x),c.byref(s.pi)))
    def read(s):
        b=c.create_string_buffer(4096); n=w.DWORD()
        return b.raw[:n.value] if k.ReadFile(s.r,b,4096,c.byref(n),None) else b''
    def write(s,t):
        d=t.encode(); n=w.DWORD()
        while d: ok(k.WriteFile(s.w,d,len(d),c.byref(n),None)); d=d[n.value:]
    def close(s):
        k.TerminateProcess(s.pi.p,1); threading.Thread(target=k.ClosePseudoConsole,args=(s.h,),daemon=True).start()
